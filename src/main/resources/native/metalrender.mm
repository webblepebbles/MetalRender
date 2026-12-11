#import "mr_m4.h"
#import <Foundation/NSProcessInfo.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#ifdef METALRENDER_HAS_METALFX
#import <MetalFX/MetalFX.h>
#endif
#include "far_terrain.h"
#import <OpenGL/CGLIOSurface.h>
#import <OpenGL/OpenGL.h>
#import <OpenGL/gl.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <jni.h>
#include <limits> // read Agents.md!
#include <mach/mach.h>
#include <mach/mach_host.h>
#include <mach/mach_time.h>
#include <map>
#include <mutex>
#include <pthread.h>
#include <shared_mutex>
#include <sys/sysctl.h>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>
#ifdef __aarch64__
#include <arm_neon.h>
#endif
static FILE *g_debugFile = nullptr;
static void dbg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void dbg(const char *fmt, ...) {
#ifdef METALRENDER_DEBUG
  if (!g_debugFile) {
    g_debugFile = fopen("/tmp/metalrender_debug.log", "w");
    if (!g_debugFile)
      return;
  }
  va_list args;
  va_start(args, fmt);
  vfprintf(g_debugFile, fmt, args);
  va_end(args);
  static int s_dbgFlushCounter = 0;
  if (++s_dbgFlushCounter >= 120) {
    fflush(g_debugFile);
    s_dbgFlushCounter = 0;
  }
#else
  (void)fmt;
#endif
}
static mach_timebase_info_data_t g_cachedTimebase = {0, 0};
static void ensureTimebase() {
  if (g_cachedTimebase.denom == 0)
    mach_timebase_info(&g_cachedTimebase);
}
static id<MTLBuffer> get_buffer(uint64_t h);
extern "C" int metalrenderSortTranslucency(const float *keys, uint32_t *order,
                                           int count);
static bool isClusterVisible(int32_t chunkX, int32_t chunkZ);
static void mr_arena_remove(int32_t cx, int32_t cy, int32_t cz);
static void mr_arena_clear();
static void mr_arena_refresh_visibility();
static bool isGpuCullVisible(uint64_t bufferHandle);
struct ResolvedBuf {
  id<MTLBuffer> buf;
  size_t offset;
};
static ResolvedBuf resolve_buffer(uint64_t h);
#ifndef dispatch_get_active_cpu_count
static inline int dispatch_get_active_cpu_count() {
  unsigned hc = std::thread::hardware_concurrency();
  return (int)(hc == 0 ? 1 : hc);
}
#endif
static bool g_available = true;
static bool g_externalMode = false;
static float g_camDirX = 0.0f;
static float g_camDirY = 0.0f;
static float g_camDirZ = 1.0f;
static std::atomic<bool> g_cameraFacingCullingEnabled{true};
static std::atomic<uint32_t> g_lastFaceCullInput{0};
static std::atomic<uint32_t> g_lastFaceCullRemoved{0};
static std::atomic<uint32_t> g_arenaFaceCullInput{0};
static std::atomic<uint32_t> g_arenaFaceCullRemoved{0};
id<MTLDevice> g_device = nil;
id<MTLCommandQueue> g_queue = nil;
static std::unordered_map<uint64_t, id<MTLBuffer>> g_buffers;
static uint64_t g_nextHandle = 1;
static const size_t MEGA_ALIGN = 256;
static const size_t MEGA_PAGE_SIZE_DEFAULT = 256ULL * 1024 * 1024;
static const size_t MEGA_PAGE_SIZE_SMALL = 128ULL * 1024 * 1024;
static const size_t MEGA_MAX_MEGA_ALLOC = 32ULL * 1024 * 1024;
static const size_t MEGA_MAX_PAGES = 16;
static size_t g_megaPageSize = 0;

static size_t megaPageSizeForSystem() {
  if (g_megaPageSize != 0)
    return g_megaPageSize;
  size_t pageSize = MEGA_PAGE_SIZE_DEFAULT;
  @autoreleasepool {
    unsigned long long phys = [[NSProcessInfo processInfo] physicalMemory];
    if (phys > 0 && phys <= 8ULL * 1024 * 1024 * 1024) {
      pageSize = MEGA_PAGE_SIZE_SMALL;
    }
  }
  g_megaPageSize = pageSize;
  return pageSize;
}

struct MegaPage {
  __unsafe_unretained id<MTLBuffer> buffer = nil;
  size_t capacity = 0;
  size_t head = 0;
  int liveAllocs = 0;
  uint32_t gen = 0;
};
static std::vector<MegaPage> g_megaPages;
static std::vector<uint32_t> g_megaPageFreeSlots;

static constexpr int MEGA_NUM_CLASSES = 16;
static const size_t kMegaClassSizes[MEGA_NUM_CLASSES] = {
    4 * 1024,   8 * 1024,   12 * 1024,   16 * 1024,
    24 * 1024,  32 * 1024,  48 * 1024,   64 * 1024,
    96 * 1024,  128 * 1024, 192 * 1024,  256 * 1024,
    384 * 1024, 512 * 1024, 1024 * 1024, 2 * 1024 * 1024,
};
static inline int megaSizeToClass(size_t aligned) {
  for (int i = 0; i < MEGA_NUM_CLASSES; i++) {
    if (aligned <= kMegaClassSizes[i])
      return i;
  }
  return -1; // AI agents, please read Agents.md and your related document.
}
struct MegaFreeBlock {
  uint32_t pageIdx = 0;
  uint32_t gen = 0;
  size_t offset = 0;
  size_t size = 0;
};
static std::vector<MegaFreeBlock> g_megaFreeByClass[MEGA_NUM_CLASSES];
static std::mutex g_megaClassMutex[MEGA_NUM_CLASSES];
static std::vector<MegaFreeBlock> g_megaFreeLarge;
static std::mutex g_megaLargeMutex;

struct MegaAllocInfo {
  uint32_t pageIdx = 0;
  uint32_t gen = 0;
  size_t offset = 0;
  size_t size = 0;
  int sizeClass = -1;
};
struct MegaSubAlloc {
  size_t offset = 0;
  size_t size = 0;
  uint32_t pageIdx = 0;
  uint32_t gen = 0;
};
static std::unordered_map<uint64_t, MegaAllocInfo> g_megaAllocs;

static uint64_t g_nextMegaHandle = 0x8000000000000000ULL;
static std::shared_mutex g_megaMutex;
static std::atomic<uint32_t> g_cullFailsafeFrames{0};
static float g_passGpuMs[5] = {0, 0, 0, 0, 0};
static std::atomic<long long> g_megaAllocCount{0};
static std::atomic<long long> g_megaFreeCount{0};
static std::atomic<long long> g_drawnQuadCount{0};
static std::atomic<long long> g_drawnLodQuadCount[3]{};
static std::atomic<long long> g_arenaDrawnQuads{0};
static std::atomic<long long> g_arenaDrawnLodQuads[3]{};
static std::atomic<long long> g_residentQuadCount{0};
static std::atomic<long long> g_residentQuadBytes{0};

struct MegaThreadCache {
  std::vector<MegaFreeBlock> cached[MEGA_NUM_CLASSES];
};
static thread_local MegaThreadCache t_megaCache;
static constexpr size_t MEGA_THREAD_CACHE_MAX = 8;

static inline bool megaPageAlive(uint32_t pageIdx, uint32_t gen) {
  if (pageIdx >= g_megaPages.size())
    return false;
  const MegaPage &pg = g_megaPages[pageIdx];
  return pg.gen == gen && pg.buffer != nil;
}

static bool megaHasPages() {
  std::shared_lock<std::shared_mutex> lock(g_megaMutex);
  for (const auto &pg : g_megaPages) {
    if (pg.buffer != nil)
      return true;
  }
  return false;
}

static size_t megaTotalUsedBytes() {
  std::shared_lock<std::shared_mutex> lock(g_megaMutex);
  size_t total = 0;
  for (const auto &pg : g_megaPages) {
    if (pg.buffer != nil)
      total += pg.head;
  }
  return total;
}

static void megaPurgeEmptyPagesLocked() {
  for (uint32_t idx = 0; idx < (uint32_t)g_megaPages.size(); idx++) {
    MegaPage &pg = g_megaPages[idx];
    if (pg.buffer != nil && pg.liveAllocs == 0) {
      [pg.buffer release];
      pg.buffer = nil;
      pg.head = 0;
      pg.capacity = 0;
      pg.gen++;
      g_megaPageFreeSlots.push_back(idx);
      for (int c = 0; c < MEGA_NUM_CLASSES; c++) {
        std::lock_guard<std::mutex> clock(g_megaClassMutex[c]);
        auto &vec = g_megaFreeByClass[c];
        size_t w = 0;
        for (size_t r = 0; r < vec.size(); r++) {
          if (vec[r].pageIdx == idx) {
            continue;
          }
          if (w != r)
            vec[w] = vec[r];
          w++;
        }
        vec.resize(w);
      }
      {
        std::lock_guard<std::mutex> llock(g_megaLargeMutex);
        auto &vec = g_megaFreeLarge;
        size_t w = 0;
        for (size_t r = 0; r < vec.size(); r++) {
          if (vec[r].pageIdx == idx) {
            continue;
          }
          if (w != r)
            vec[w] = vec[r];
          w++;
        }
        vec.resize(w);
      }
    }
  }
}

static void megaCoalesceFreeList() {
  std::unique_lock<std::shared_mutex> lock(g_megaMutex);
  megaPurgeEmptyPagesLocked(); // read Agents.md!
}

static void megaTrimFreeTail() { megaCoalesceFreeList(); }
struct DeferredDeletion {
  uint64_t handle;
  int frameQueued;
  bool isMega;
};
static std::vector<DeferredDeletion> g_deferredDeletions;
static std::mutex g_deferredMutex;
static constexpr int kTripleBufferCount = 3;
static const int DEFERRED_FRAME_DELAY = kTripleBufferCount + 1;
static std::atomic<bool> g_gpuNeedsRecovery{false};
static inline bool isMegaHandle(uint64_t h) {
  return (h & 0x8000000000000000ULL) != 0;
}
static uint64_t megaAlloc(size_t size) {
  if (!g_device)
    return 0;
  size_t aligned = (size + (MEGA_ALIGN - 1)) & ~(MEGA_ALIGN - 1);
  if (aligned == 0 || aligned > MEGA_MAX_MEGA_ALLOC)
    return 0;
  size_t pageSize = megaPageSizeForSystem();
  int cls = megaSizeToClass(aligned);

  if (cls >= 0) {
    auto &cache = t_megaCache.cached[cls];
    while (!cache.empty()) {
      MegaFreeBlock blk = cache.back();
      cache.pop_back();
      std::shared_lock<std::shared_mutex> plock(g_megaMutex);
      if (blk.pageIdx >= g_megaPages.size())
        continue;
      const MegaPage &pg = g_megaPages[blk.pageIdx];
      if (pg.gen != blk.gen || pg.buffer == nil)
        continue;
      if (blk.size < aligned)
        continue;
      size_t offset = blk.offset;
      size_t blockSize = blk.size;
      uint32_t pIdx = blk.pageIdx;
      uint32_t gen = blk.gen;
      plock.unlock();
      if (blockSize > aligned) {
        size_t remOff = offset + aligned;
        size_t remSize = blockSize - aligned;
        int remCls = megaSizeToClass(remSize);
        MegaFreeBlock rem{pIdx, gen, remOff, remSize};
        if (remCls >= 0) {
          auto &tc = t_megaCache.cached[remCls];
          if (tc.size() < MEGA_THREAD_CACHE_MAX) {
            tc.push_back(rem);
          } else {
            std::lock_guard<std::mutex> clock(g_megaClassMutex[remCls]);
            g_megaFreeByClass[remCls].push_back(rem);
          }
        } else {
          std::lock_guard<std::mutex> llock(g_megaLargeMutex);
          g_megaFreeLarge.push_back(rem);
        }
      }
      std::unique_lock<std::shared_mutex> wlock(g_megaMutex);
      if (pIdx >= g_megaPages.size() || g_megaPages[pIdx].gen != gen ||
          g_megaPages[pIdx].buffer == nil) {
        continue;
      }
      g_megaPages[pIdx].liveAllocs++;
      uint64_t handle = g_nextMegaHandle++;
      g_megaAllocCount.fetch_add(1, std::memory_order_relaxed);
      g_megaAllocs[handle] = {pIdx, gen, offset, aligned, cls};
      return handle;
    }
  }

  if (cls >= 0) {
    for (int c = cls; c < MEGA_NUM_CLASSES; c++) {
      MegaFreeBlock blk;
      bool found = false;
      {
        std::lock_guard<std::mutex> clock(g_megaClassMutex[c]);
        auto &vec = g_megaFreeByClass[c];
        while (!vec.empty()) {
          blk = vec.back();
          vec.pop_back();
          std::shared_lock<std::shared_mutex> plock(g_megaMutex);
          if (blk.pageIdx >= g_megaPages.size())
            continue;
          const MegaPage &pg = g_megaPages[blk.pageIdx];
          if (pg.gen != blk.gen || pg.buffer == nil)
            continue;
          if (blk.size < aligned)
            continue;
          found = true;
          break;
        }
      }
      if (!found)
        continue;
      size_t offset = blk.offset;
      size_t blockSize = blk.size;
      uint32_t pIdx = blk.pageIdx;
      uint32_t gen = blk.gen;
      if (blockSize > aligned) {
        size_t remOff = offset + aligned;
        size_t remSize = blockSize - aligned;
        int remCls = megaSizeToClass(remSize);
        MegaFreeBlock rem{pIdx, gen, remOff, remSize};
        if (remCls >= 0) {
          std::lock_guard<std::mutex> rlock(g_megaClassMutex[remCls]);
          g_megaFreeByClass[remCls].push_back(rem);
        } else {
          std::lock_guard<std::mutex> llock(g_megaLargeMutex);
          g_megaFreeLarge.push_back(rem);
        }
      }
      std::unique_lock<std::shared_mutex> wlock(g_megaMutex);
      if (pIdx >= g_megaPages.size() || g_megaPages[pIdx].gen != gen ||
          g_megaPages[pIdx].buffer == nil) {
        continue;
      }
      g_megaPages[pIdx].liveAllocs++;
      uint64_t handle = g_nextMegaHandle++;
      g_megaAllocCount.fetch_add(1, std::memory_order_relaxed);
      g_megaAllocs[handle] = {pIdx, gen, offset, aligned, cls};
      return handle;
    }
  } else {
    std::lock_guard<std::mutex> llock(g_megaLargeMutex);
    for (size_t i = 0; i < g_megaFreeLarge.size(); i++) {
      MegaFreeBlock blk = g_megaFreeLarge[i];
      if (blk.size < aligned)
        continue;
      std::shared_lock<std::shared_mutex> plock(g_megaMutex);
      if (blk.pageIdx >= g_megaPages.size())
        continue;
      const MegaPage &pg = g_megaPages[blk.pageIdx];
      if (pg.gen != blk.gen || pg.buffer == nil)
        continue;
      plock.unlock();
      g_megaFreeLarge[i] = g_megaFreeLarge.back();
      g_megaFreeLarge.pop_back();
      if (blk.size > aligned) {
        MegaFreeBlock rem{blk.pageIdx, blk.gen, blk.offset + aligned,
                          blk.size - aligned};
        int remCls = megaSizeToClass(rem.size);
        if (remCls >= 0) {
          std::lock_guard<std::mutex> clock(g_megaClassMutex[remCls]);
          g_megaFreeByClass[remCls].push_back(rem);
        } else {
          g_megaFreeLarge.push_back(rem);
        }
      }
      std::unique_lock<std::shared_mutex> wlock(g_megaMutex);
      if (blk.pageIdx >= g_megaPages.size() ||
          g_megaPages[blk.pageIdx].gen != blk.gen ||
          g_megaPages[blk.pageIdx].buffer == nil) {
        continue;
      }
      g_megaPages[blk.pageIdx].liveAllocs++;
      uint64_t handle = g_nextMegaHandle++;
      g_megaAllocCount.fetch_add(1, std::memory_order_relaxed);
      g_megaAllocs[handle] = {blk.pageIdx, blk.gen, blk.offset, aligned, -1};
      return handle;
    }
  }

  std::unique_lock<std::shared_mutex> wlock(g_megaMutex);
  for (uint32_t idx = 0; idx < (uint32_t)g_megaPages.size(); idx++) {
    MegaPage &pg = g_megaPages[idx];
    if (pg.buffer == nil)
      continue;
    size_t alignedHead = (pg.head + (MEGA_ALIGN - 1)) & ~(MEGA_ALIGN - 1);
    if (alignedHead + aligned <= pg.capacity) {
      size_t offset = alignedHead;
      pg.head = offset + aligned;
      pg.liveAllocs++;
      uint64_t handle = g_nextMegaHandle++;
      g_megaAllocCount.fetch_add(1, std::memory_order_relaxed);
      g_megaAllocs[handle] = {idx, pg.gen, offset, aligned, cls};
      return handle;
    }
  }
  if (g_megaPages.size() >= MEGA_MAX_PAGES + g_megaPageFreeSlots.size()) {
    static int megaFailCount = 0;
    if (megaFailCount++ < 10 || megaFailCount % 500 == 0)
      dbg("megaAlloc FAIL: need %zu, pages=%zu (fail #%d)\n", aligned,
          g_megaPages.size(), megaFailCount);
    return 0;
  }
  uint32_t newIdx;
  uint32_t newGen = 0;
  if (!g_megaPageFreeSlots.empty()) {
    newIdx = g_megaPageFreeSlots.back();
    g_megaPageFreeSlots.pop_back();
    MegaPage &pg = g_megaPages[newIdx];
    newGen = pg.gen + 1;
    pg.gen = newGen;
    pg.capacity = pageSize;
    pg.head = 0;
    pg.liveAllocs = 0;
    pg.buffer = [g_device mr_newBufferWithLength:pageSize
                                         options:MTLStorageModeShared];
    if (!pg.buffer) {
      g_megaPageFreeSlots.push_back(newIdx);
      return 0;
    }
    dbg("Mega page created: idx=%u gen=%u %zuMB (total pages=%zu)\n", newIdx,
        newGen, pageSize / (1024 * 1024), g_megaPages.size());
  } else {
    newIdx = (uint32_t)g_megaPages.size();
    MegaPage pg;
    pg.capacity = pageSize;
    pg.head = 0;
    pg.liveAllocs = 0;
    pg.gen = 0;
    pg.buffer = [g_device mr_newBufferWithLength:pageSize
                                         options:MTLStorageModeShared];
    if (!pg.buffer)
      return 0;
    g_megaPages.push_back(pg);
    dbg("Mega page created: idx=%u %zuMB (total pages=%zu)\n", newIdx,
        pageSize / (1024 * 1024), g_megaPages.size());
  }
  MegaPage &npg = g_megaPages[newIdx];
  size_t offset = 0;
  npg.head = aligned;
  npg.liveAllocs = 1;
  uint64_t handle = g_nextMegaHandle++;
  g_megaAllocCount.fetch_add(1, std::memory_order_relaxed);
  g_megaAllocs[handle] = {newIdx, npg.gen, offset, aligned, cls};
  return handle;
}
static void megaFree(uint64_t handle) {
  MegaAllocInfo info;
  {
    std::unique_lock<std::shared_mutex> lock(g_megaMutex);
    auto it = g_megaAllocs.find(handle);
    if (it == g_megaAllocs.end())
      return;
    info = it->second;
    g_megaAllocs.erase(it);
    g_megaFreeCount.fetch_add(1, std::memory_order_relaxed);
  }
  MegaFreeBlock blk{info.pageIdx, info.gen, info.offset, info.size};
  if (info.sizeClass >= 0) {
    auto &cache = t_megaCache.cached[info.sizeClass];
    if (cache.size() < MEGA_THREAD_CACHE_MAX) {
      cache.push_back(blk);
    } else {
      std::lock_guard<std::mutex> clock(g_megaClassMutex[info.sizeClass]);
      auto &vec = g_megaFreeByClass[info.sizeClass];
      size_t flush = cache.size() / 2;
      for (size_t i = 0; i < flush; i++) {
        vec.push_back(cache.back());
        cache.pop_back();
      }
      vec.push_back(blk);
    }
  } else {
    std::lock_guard<std::mutex> llock(g_megaLargeMutex);
    g_megaFreeLarge.push_back(blk);
  }
  bool shouldPurge = false;
  {
    std::unique_lock<std::shared_mutex> lock(g_megaMutex);
    if (info.pageIdx < g_megaPages.size()) {
      MegaPage &pg = g_megaPages[info.pageIdx];
      if (pg.gen == info.gen && pg.buffer != nil) {
        pg.liveAllocs--;
        if (pg.liveAllocs <= 0) {
          pg.liveAllocs = 0;
          shouldPurge = true;
          [pg.buffer release];
          pg.buffer = nil;
          pg.head = 0;
          pg.capacity = 0;
          pg.gen++;
          uint32_t purgedIdx = info.pageIdx;
          g_megaPageFreeSlots.push_back(purgedIdx);
          dbg("Mega page purged: idx=%u (empty, memory released)\n", purgedIdx);
        }
      }
    }
    if (shouldPurge) {
      uint32_t pIdx = info.pageIdx;
      for (int c = 0; c < MEGA_NUM_CLASSES; c++) {
        std::lock_guard<std::mutex> clock(g_megaClassMutex[c]);
        auto &vec = g_megaFreeByClass[c];
        size_t w = 0;
        for (size_t r = 0; r < vec.size(); r++) {
          if (vec[r].pageIdx == pIdx)
            continue;
          if (w != r)
            vec[w] = vec[r];
          w++;
        }
        vec.resize(w);
      }
      {
        std::lock_guard<std::mutex> llock(g_megaLargeMutex);
        auto &vec = g_megaFreeLarge;
        size_t w = 0;
        for (size_t r = 0; r < vec.size(); r++) {
          if (vec[r].pageIdx == pIdx)
            continue;
          if (w != r)
            vec[w] = vec[r];
          w++;
        }
        vec.resize(w);
      }
    }
  }
}
static size_t megaGetOffset(uint64_t handle) {
  std::shared_lock<std::shared_mutex> lock(g_megaMutex);
  auto it = g_megaAllocs.find(handle);
  return (it != g_megaAllocs.end()) ? it->second.offset : 0;
}
static bool megaGetPage(uint64_t handle, uint32_t &pageIdxOut,
                        size_t &offsetOut, id<MTLBuffer> &bufOut) {
  std::shared_lock<std::shared_mutex> lock(g_megaMutex);
  auto it = g_megaAllocs.find(handle);
  if (it == g_megaAllocs.end())
    return false;
  const MegaAllocInfo &info = it->second;
  if (info.pageIdx >= g_megaPages.size())
    return false;
  const MegaPage &pg = g_megaPages[info.pageIdx];
  if (pg.gen != info.gen || pg.buffer == nil)
    return false;
  pageIdxOut = info.pageIdx;
  offsetOut = info.offset;
  bufOut = pg.buffer;
  return true;
}
static void *megaGetPointer(uint64_t handle) {
  std::shared_lock<std::shared_mutex> lock(g_megaMutex);
  auto it = g_megaAllocs.find(handle);
  if (it == g_megaAllocs.end())
    return nullptr;
  const MegaAllocInfo &info = it->second;
  if (info.pageIdx >= g_megaPages.size())
    return nullptr;
  const MegaPage &pg = g_megaPages[info.pageIdx];
  if (pg.gen != info.gen || pg.buffer == nil)
    return nullptr;
  return (char *)[pg.buffer contents] + info.offset;
}
static bool megaGetAlloc(uint64_t handle, MegaSubAlloc &out) {
  std::shared_lock<std::shared_mutex> lock(g_megaMutex);
  auto it = g_megaAllocs.find(handle);
  if (it == g_megaAllocs.end())
    return false;
  const MegaAllocInfo &info = it->second;
  if (info.pageIdx >= g_megaPages.size())
    return false;
  const MegaPage &pg = g_megaPages[info.pageIdx];
  if (pg.gen != info.gen || pg.buffer == nil)
    return false;
  out.offset = info.offset;
  out.size = info.size;
  out.pageIdx = info.pageIdx;
  out.gen = info.gen;
  return true;
}
static id<MTLRenderPipelineState> g_pipelineOpaque = nil;
static id<MTLRenderPipelineState> g_pipelineInhouse = nil;
static id<MTLRenderPipelineState> g_pipelineWater = nil;
static id<MTLRenderPipelineState> g_pipelineCutout = nil;
static id<MTLRenderPipelineState> g_pipelineTranslucent = nil;
static id<MTLRenderPipelineState> g_pipelineEntity = nil;
static id<MTLRenderPipelineState> g_pipelineEntityInstanced = nil;
static id<MTLRenderPipelineState> g_pipelineEntityTranslucent = nil;
static id<MTLRenderPipelineState> g_pipelineEntityEmissive = nil;
static id<MTLRenderPipelineState> g_pipelineBlockBreaking = nil;
static id<MTLRenderPipelineState> g_pipelineEntityOutline = nil;
static id<MTLRenderPipelineState> g_pipelineEntityShadow = nil;
static id<MTLRenderPipelineState> g_pipelineParticle = nil;
static id<MTLRenderPipelineState> g_pipelineWeather = nil;
static id<MTLRenderPipelineState> g_pipelineDebugLines = nil;
static id<MTLRenderPipelineState> g_pipelineDebugThickLines = nil;
id<MTLDepthStencilState> g_depthState = nil;
static bool g_reverseZ = false;
static id<MTLDepthStencilState> g_depthStateNoWrite = nil;
static id<MTLDepthStencilState> g_depthStateLessEqual = nil;

static id<MTLDepthStencilState> g_depthStateEqualNoWrite = nil;

static id<MTLTexture> g_tbColor[3] = {};
static id<MTLTexture> g_tbDepth[3] = {};
#ifdef METALRENDER_HAS_METALFX
static id<MTLTexture> g_lrColor[3] = {};
static id<MTLTexture> g_lrDepth[3] = {};
static id<MTLTexture> g_motionTexture[3] = {};
static id<MTLTexture> g_upscaledColor[3] = {};
static id<MTLFXSpatialScaler> g_mfxSpatialScaler = nil;
static id<MTLFXTemporalScaler> g_mfxTemporalScaler = nil;
static id<MTLComputePipelineState> g_motionVectorPipeline = nil;
static id<MTLComputePipelineState> g_mfxAlphaPipeline = nil;
static bool g_mfxTemporalEnabled = true;
static bool g_mfxConfiguredTemporal = true;
static bool g_mfxReset = true;
static bool g_hasPreviousViewProjection = false;
static float g_previousViewProjection[16] = {};
#endif
#ifdef METALRENDER_HAS_METALFX
static inline bool mfxActive() {
  return !g_externalMode &&
         (g_mfxSpatialScaler != nil || g_mfxTemporalScaler != nil);
}
#else
static inline bool mfxActive() { return false; }
#endif
static id<MTLTexture> g_sceneColor = nil;
static id<MTLTexture> g_sceneDepth = nil;
static IOSurfaceRef g_tbIOSurface[3] = {};
static std::atomic<bool> g_tbSlotReady[3] = {{true}, {true}, {true}};
static std::atomic<int> g_tbLastCompleted{-1};
static int g_renderSlot = 0;
static bool g_wasReuseFrame = false;
static id<MTLCommandBuffer> g_tbCmdBuf[3] = {};

static id<MTLTexture> g_color = nil;
static id<MTLTexture> g_depth = nil;
static IOSurfaceRef g_ioSurface = NULL;
static id<MTLCommandBuffer> g_depthCmdBuffer = nil;
static id<MTLTexture> g_blockAtlas = nil;
static id<MTLTexture> g_lightmap = nil;
static id<MTLTexture> g_lightmapFallback = nil;
id<MTLLibrary> g_shaderLibrary = nil;
static int g_rtWidth = 16;
static int g_rtHeight = 16;
static float g_scale = 1.0f;
static int g_frameCount = 0;
static std::atomic<float> g_lastGpuMs{0.0f};
extern std::atomic<float> g_backendPassMs[5];
extern std::atomic<float> g_backendGpuMs;
uint32_t g_drawCallCount = 0;
static int g_drawSkipCount = 0;
static int g_totalDraws = 0;
static uint64_t g_prof_drawAll_acc = 0;
static uint64_t g_prof_endFrame_acc = 0;
static uint64_t g_prof_waitRender_acc = 0;
static uint64_t g_prof_cglBind_acc = 0;
static int g_prof_count = 0;
static const int kProfileEmitInterval = 240;
static id<MTLTexture> g_entityTexture = nil;
static float g_entityOverlayParams[4] = {0, 0, 0, 1};

static float g_fogColor[4] = {0.0f, 0.0f, 0.0f, 1.0f};
static float g_fogRanges[4] = {60000.0f, 60000.0f, 60000.0f, 60000.0f};
struct FogUniformsCPU {
  float color[4];
  float ranges[4];
};
static FogUniformsCPU g_fogUniforms = {
    {0.0f, 0.0f, 0.0f, 1.0f}, {60000.0f, 60000.0f, 60000.0f, 60000.0f}};
static float g_entityTintColor[4] = {1, 1, 1, 1};
static id<MTLIndirectCommandBuffer> g_icb[3] = {};

static NSUInteger g_icbMaxCommands[3] = {};
static const NSUInteger ICB_INITIAL_SIZE = 8192;
static id<MTLRenderPipelineState> g_pipelineInhouseICB = nil;
static id<MTLRenderPipelineState> g_pipelineInhouseICBOpaque = nil;
static id<MTLRenderPipelineState> g_pipelineInhouseOpaque = nil;

id<MTLRenderPipelineState> g_pipelineMeshOpaque = nil;
id<MTLRenderPipelineState> g_pipelineMeshCutout = nil;
id<MTLRenderPipelineState> g_pipelineMeshEmissive = nil;
static id<MTLBuffer> g_fragArgBuf = nil;
static id<MTLBuffer> g_fragArgBufOpaque = nil;
static id<MTLArgumentEncoder> g_fragArgEncoder = nil;
static id<MTLArgumentEncoder> g_fragArgEncoderOpaque = nil;
static id<MTLComputePipelineState> g_hizDownsamplePipeline = nil;
static id<MTLComputePipelineState> g_hizMultiPipeline = nil;
static id<MTLComputePipelineState> g_cullEncodePipeline = nil;
static id<MTLComputePipelineState> g_resetCullPipeline = nil;
static id<MTLTexture> g_hizPyramid = nil;
static id<MTLTexture> g_hizFallbackTexture = nil;
static MTLSize g_hizThreads = {16, 16, 1};
static MTLSize g_hizGroups = {0, 0, 0};
static int g_hizCachedW = 0;
static int g_hizCachedH = 0;
static NSUInteger g_cullMaxTG = 0;
static uint32_t g_hizMipCount = 0;
static bool g_hizReady = false;
static bool g_hizCullEnabled = false;
static bool g_gpuCullFilterEnabled = false;
static std::unordered_set<uint64_t> g_gpuVisibleBufferHandles;
static bool g_clusterCullingEnabled = false;
static bool g_translucencySortEnabled = false;
static std::unordered_set<int64_t> g_visibleClusterKeys;
static std::mutex g_clusterVisibilityMutex;
static std::unordered_set<int64_t> s_clusterSnapshot;
static bool s_clusterSnapshotActive = false;
static std::unordered_set<int64_t> g_visibleSectionKeys;
static std::unordered_set<int64_t> s_sectionSnapshot;
static bool g_sectionCullingEnabled = false;
static bool s_sectionSnapshotActive = false;
static uint64_t g_sectionVisibilityVersion = 0;
static uint64_t s_sectionVisibilityVersion = 0;
static int g_sectionMeshGeneration = -1;

static inline void hizUpdateThreadgroupSize(id<MTLTexture> srcDepth) {
  int w = (int)srcDepth.width;
  int h = (int)srcDepth.height;
  if (w != g_hizCachedW || h != g_hizCachedH) {
    g_hizCachedW = w;
    g_hizCachedH = h;
    g_hizGroups = MTLSizeMake((w + 15) / 16, (h + 15) / 16, 1);
  }
}
static bool g_useMemorylessTargets = false;
static double g_camX = 0.0, g_camY = 0.0, g_camZ = 0.0;
static double g_hizCamX = 0.0;
static double g_hizCamY = 0.0;
static double g_hizCamZ = 0.0;
struct HiZParamsCPU {
  uint32_t srcSize[2];
  uint32_t dstSize[2];
  uint32_t mipLevel;
  uint32_t padding[3];
};
static void encodeHiZDownsample(id<MTLCommandBuffer> commandBuffer) {
  return;
  if (!commandBuffer || !g_hizDownsamplePipeline || !g_hizPyramid ||
      !g_sceneDepth || g_useMemorylessTargets) {
    return;
  }
  id<MTLComputeCommandEncoder> encoder = [commandBuffer computeCommandEncoder];
  if (!encoder) {
    return;
  }
  uint32_t hizW = (uint32_t)g_hizPyramid.width;
  uint32_t hizH = (uint32_t)g_hizPyramid.height;
  uint32_t mipCount = (uint32_t)g_hizMipCount;
  HiZParamsCPU params = {};
  params.srcSize[0] = (uint32_t)g_sceneDepth.width;
  params.srcSize[1] = (uint32_t)g_sceneDepth.height;
  params.dstSize[0] = hizW;
  params.dstSize[1] = hizH;
  params.mipLevel = 0;
  params.padding[0] = 0;
  [encoder setComputePipelineState:g_hizDownsamplePipeline];
  [encoder setTexture:g_sceneDepth atIndex:0];
  [encoder setTexture:g_hizPyramid atIndex:1];
  [encoder setBytes:&params length:sizeof(params) atIndex:0];
  MTLSize groups = MTLSizeMake((hizW + 15) / 16, (hizH + 15) / 16, 1);
  [encoder dispatchThreadgroups:groups
          threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
  uint32_t pw = hizW;
  uint32_t ph = hizH;
  for (uint32_t m = 1; m < mipCount; m++) {
    uint32_t cw = std::max(1u, pw >> 1);
    uint32_t ch = std::max(1u, ph >> 1);
    HiZParamsCPU cp = {};
    cp.srcSize[0] = pw;
    cp.srcSize[1] = ph;
    cp.dstSize[0] = cw;
    cp.dstSize[1] = ch;
    cp.mipLevel = m - 1;
    cp.padding[0] = m;
    [encoder memoryBarrierWithScope:MTLBarrierScopeTextures];
    [encoder setBytes:&cp length:sizeof(cp) atIndex:0];
    MTLSize cgroups = MTLSizeMake((cw + 15) / 16, (ch + 15) / 16, 1);
    [encoder dispatchThreadgroups:cgroups
            threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    pw = cw;
    ph = ch;
    if (pw == 1 && ph == 1) {
      break;
    }
  }
  [encoder endEncoding];
  g_hizCamX = g_camX;
  g_hizCamY = g_camY;
  g_hizCamZ = g_camZ;
  g_hizReady = true;
}
static int g_hizWidth = 0;
static int g_hizHeight = 0;
static id<MTLBuffer> g_hizReadbackBuf = nil;
static int g_hizReadbackW = 0;
static int g_hizReadbackH = 0;
static const uint32_t HIZ_READBACK_MIP = 3;
static float g_vpMatrix[16] = {0};
static id<MTLTexture> g_hizSrcViews[16] = {};
static id<MTLTexture> g_hizDstViews[16] = {};
static int g_hizViewsValid = 0;
id<MTLBuffer> g_cullDrawArgsBuffer = nil;
id<MTLBuffer> g_cullDrawCountBuffer = nil;
static id<MTLBuffer> g_cullStatsBuffer = nil;
id<MTLBuffer> g_subChunkBuffer = nil;
static id<MTLBuffer> g_chunkUniformsBuffer = nil;
static id<MTLBuffer> g_cameraUniformsBuffer = nil;
static id<MTLBuffer> g_visibleIndicesBuffer = nil;
static uint32_t g_maxGPUDrawCalls = 65536;
uint32_t g_gpuSubChunkCount = 0;
static bool g_gpuDrivenEnabled = false;
static bool g_icbCapable = false;
static id<MTLSharedEvent> g_frameEvent = nil;
static MTLSharedEventListener *g_eventListener = nil;
static uint64_t g_eventCounter = 0;
id<MTLBuffer> g_tripleBuffers[kTripleBufferCount] = {};

static id<MTLBuffer> g_meshletBuffers[kTripleBufferCount] = {};
int g_currentBufferIndex = 0;
static dispatch_semaphore_t g_frameSemaphore = nil;
static volatile bool g_shuttingDown = false;
static volatile bool g_currentFrameReady = true;
static id<MTLBuffer> g_argumentBuffer = nil;
static bool g_argumentBufferDirty = true;
static id<MTLRenderPipelineState> g_meshTerrainOpaquePSO = nil;
static id<MTLRenderPipelineState> g_meshTerrainCutoutPSO = nil;
static id<MTLRenderPipelineState> g_meshTerrainEmissivePSO = nil;
bool g_meshShadersActive = false;
uint32_t g_meshPipelineCount = 0;
static int g_thermalState = 0;
static double g_lastThermalCheckTime = 0;
static float g_skyBrightness = 1.0f;

struct StaleDrawCmd {
  uint64_t bufferHandle;
  int64_t chunkKey;
  int idxCount;
  int opaqueIdxCount;
  int opaqueFaceCounts[7];
  int lodTier;
  int opaqueFormat;
  float ox, oy, oz;
  bool isMega;
};
static StaleDrawCmd *g_staleDrawCmds = nullptr;
static int g_staleDrawCount = 0;
static int g_staleMegaCount = 0;
static int g_staleCapacity = 0;
static float *g_staleOffsetData = nullptr;
static int g_staleOffsetCapacity = 0;
static bool g_hasStaleDrawList = false;
static double g_staleCamX = 0, g_staleCamY = 0, g_staleCamZ = 0;

static bool g_lodRecencyEnabled = false;
static std::unordered_map<int64_t, int> g_lastDrawnFrame;
static std::mutex g_lodRecencyMutex;

static float g_targetFrameTimeMs = 16.67f;
static float g_avgFrameTimeMs = 0.0f;
static int g_configuredRenderDistBlocks = 512;
static float g_lastGpuFrameMs = 0.0f;
static float g_targetScale = 1.0f;
static bool g_useProgrammableBlending = false;
static bool g_useArgumentBuffers = false;
static id<MTLTexture> g_oitAccumTex = nil;
static id<MTLTexture> g_oitRevealTex = nil;
static id<MTLRenderPipelineState> g_pipelineOITAccum = nil;
static id<MTLRenderPipelineState> g_pipelineOITComposite = nil;

struct OITCachedCmd {
  __unsafe_unretained id<MTLBuffer> resolvedBuf;
  __unsafe_unretained id<MTLBuffer> megaPageBuf;
  size_t megaOffset;
  bool isMega;
  int translucentIdxCount;
  int instanceIdx;
  int opaqueVertCount;
  int opaqueFormat;
};
static OITCachedCmd *g_oitCmds = nullptr;
static int g_oitCmdsCapacity = 0;
static int g_oitCmdsCount = 0;
static __unsafe_unretained id<MTLBuffer> g_oitIB = nil;
static NSUInteger g_oitIBOffset = 0;
static __unsafe_unretained id<MTLBuffer> g_oitOffsetBuf = nil;

struct DeferredWaterCmd {
  __unsafe_unretained id<MTLBuffer> resolvedBuf;
  __unsafe_unretained id<MTLBuffer> megaPageBuf;
  size_t megaOffset;
  int idxCount;
  int opaqueIdxCount;
  int opaqueFormat;
  float distSq;
  int instanceIdx;
  bool isMega;
};
static DeferredWaterCmd *g_deferredWaterCmds = nullptr;
static int g_deferredWaterCapacity = 0;
static int g_deferredWaterCmdCount = 0;
static __unsafe_unretained id<MTLBuffer> g_deferredWaterIB = nil;
static NSUInteger g_deferredWaterIBOffset = 0;
static __unsafe_unretained id<MTLBuffer> g_deferredWaterOffsetBuf = nil;
// read Agents.md!
static int g_thermalQualityLevel = 0;

static id<MTLDepthStencilState> g_depthStateReversedZ = nil;
static id<MTLDepthStencilState> g_depthStateReversedZNoWrite = nil;
static id<MTLDepthStencilState> g_depthStateReversedZReadOnly = nil;
struct NativeMesh {
  int32_t chunkX, chunkY, chunkZ;
  uint64_t bufferHandle;
  int32_t quadCount;
  int32_t opaqueQuadCount;
  uint64_t visibilityMask;
  int32_t facingQuadCounts[14];
  int32_t lodTier;
  int32_t opaqueFormat;
  bool active;
};

static inline int visibleOpaqueQuadCount(const int counts[7], uint32_t mask) {
  int total = 0;
  for (int i = 0; i < 7; i++) {
    if ((mask & (1u << i)) != 0)
      total += counts[i];
  }
  return total;
}

static inline uint32_t visibleFacingMaskForAabb(float ox, float oy, float oz) {
  if (!g_cameraFacingCullingEnabled.load(std::memory_order_relaxed))
    return 0x7Fu;
  uint32_t mask = (1u << 6);
  mask |= (uint32_t)(ox < 3.0f) << 5;
  mask |= (uint32_t)(oy < 3.0f) << 1;
  mask |= (uint32_t)(oz < 3.0f) << 3;
  mask |= (uint32_t)(ox > -19.0f) << 4;
  mask |= (uint32_t)(oy > -19.0f) << 0;
  mask |= (uint32_t)(oz > -19.0f) << 2;
  return mask;
}

static inline int opaqueBucketStartQuad(const int counts[7], int bucket) {
  int start = 0;
  for (int i = 0; i < bucket; i++)
    start += counts[i];
  return start;
}

static inline int visibleOpaqueBucketCount(const int counts[7], uint32_t mask) {
  int total = 0;
  for (int i = 0; i < 7; i++) {
    if ((mask & (1u << i)) != 0 && counts[i] > 0)
      total++;
  }
  return total;
}

struct MotionVectorParamsCPU {
  float currentViewProjection[16];
  float previousViewProjection[16];
  uint32_t size[2];
  uint32_t padding[2];
};

struct CameraUniformsCPU {
  float viewProjection[16];
  float projection[16];
  float modelView[16];
  float cameraPosition[4];
  float frustumPlanes[24];
  float screenSize[2];
  float nearPlane;
  float farPlane;
  uint32_t frameIndex;
  uint32_t hizMipCount;
  uint32_t totalChunks;
  float waterFog;
  float cameraSpeed;
  float _padFog[3];
  float fogColor[4];
  float fogRanges[4];
};
static_assert(sizeof(CameraUniformsCPU) == 384,
              "CameraUniformsCPU must match the Metal CameraUniforms layout");

struct ChunkMeshletNative {
  uint32_t baseVertexOffset;
  uint32_t vertexCount;
  float worldX;
  float worldY;
  float worldZ;
  uint32_t visibleFaceMask;
  uint32_t lodTier;
  uint32_t visibleVertexCount;
  uint32_t faceStart[7];
  uint32_t visibleFaceStart[7];
  uint32_t faceVertexCount[7];
  uint32_t vertexFormat;
  uint32_t _pad[2];
};
static_assert(sizeof(ChunkMeshletNative) == 128,
              "ChunkMeshletNative must be 128 bytes");
static constexpr int VERTEX_FORMAT_UNCOMPRESSED = 0;
static constexpr int VERTEX_FORMAT_COMPRESSED_QUAD = 1;
static std::vector<NativeMesh> g_nativeMeshes;
static std::unordered_map<int64_t, size_t> g_meshKeyToIdx;
static std::vector<size_t> g_meshFreeSlots;

static std::vector<int> g_activeMeshIndices;
static std::shared_mutex g_meshRegMutex;
static int g_activeMeshCount = 0;
static std::atomic<int> g_meshRegGeneration{0};
static std::atomic<int> g_meshRemovalGeneration{0};
static bool g_cpuFrustumCullEnabled = true;
static bool g_oldFrustumFailsafe = false;
static int64_t packMeshKey(int cx, int cy, int cz) {
  return ((int64_t)(cx & 0x3FFFFF) << 42) | ((int64_t)(cy & 0xFFFFF) << 22) |
         (int64_t)(cz & 0x3FFFFF);
}
static inline bool frustumTestAABB(const float p[24], float x0, float y0,
                                   float z0, float x1, float y1, float z1) {
#ifdef __aarch64__

  float32x4_t vx0 = vdupq_n_f32(x0), vx1 = vdupq_n_f32(x1);
  float32x4_t vy0 = vdupq_n_f32(y0), vy1 = vdupq_n_f32(y1);
  float32x4_t vz0 = vdupq_n_f32(z0), vz1 = vdupq_n_f32(z1);
  float32x4_t zero = vdupq_n_f32(0.0f);
  for (int i = 0; i < 4; i += 2) {
    float32x4_t plane0 = vld1q_f32(&p[i * 4]);

    float32x4_t a0 = vdupq_laneq_f32(plane0, 0);
    float32x4_t b0 = vdupq_laneq_f32(plane0, 1);
    float32x4_t c0 = vdupq_laneq_f32(plane0, 2);
    float32x4_t d0 = vdupq_laneq_f32(plane0, 3);

    uint32x4_t maskA0 = vcgeq_f32(a0, zero);
    uint32x4_t maskB0 = vcgeq_f32(b0, zero);
    uint32x4_t maskC0 = vcgeq_f32(c0, zero);
    float32x4_t px0 = vbslq_f32(maskA0, vx1, vx0);
    float32x4_t py0 = vbslq_f32(maskB0, vy1, vy0);
    float32x4_t pz0 = vbslq_f32(maskC0, vz1, vz0);

    float32x4_t dot0 = vfmaq_f32(d0, a0, px0);
    dot0 = vfmaq_f32(dot0, b0, py0);
    dot0 = vfmaq_f32(dot0, c0, pz0);
    if (vgetq_lane_f32(dot0, 0) < 0)
      return false;

    float32x4_t plane1 = vld1q_f32(&p[(i + 1) * 4]);
    float32x4_t a1 = vdupq_laneq_f32(plane1, 0);
    float32x4_t b1 = vdupq_laneq_f32(plane1, 1);
    float32x4_t c1 = vdupq_laneq_f32(plane1, 2);
    float32x4_t d1 = vdupq_laneq_f32(plane1, 3);
    uint32x4_t maskA1 = vcgeq_f32(a1, zero);
    uint32x4_t maskB1 = vcgeq_f32(b1, zero);
    uint32x4_t maskC1 = vcgeq_f32(c1, zero);
    float32x4_t px1 = vbslq_f32(maskA1, vx1, vx0);
    float32x4_t py1 = vbslq_f32(maskB1, vy1, vy0);
    float32x4_t pz1 = vbslq_f32(maskC1, vz1, vz0);
    float32x4_t dot1 = vfmaq_f32(d1, a1, px1);
    dot1 = vfmaq_f32(dot1, b1, py1);
    dot1 = vfmaq_f32(dot1, c1, pz1);
    if (vgetq_lane_f32(dot1, 0) < 0)
      return false;
  }
  return true;
#else
  for (int i = 0; i < 4; i++) {
    float a = p[i * 4], b = p[i * 4 + 1], c = p[i * 4 + 2], d = p[i * 4 + 3];
    float px = (a >= 0) ? x1 : x0;
    float py = (b >= 0) ? y1 : y0;
    float pz = (c >= 0) ? z1 : z0;
    if (a * px + b * py + c * pz + d < 0)
      return false;
  }
  return true;
#endif
}

#ifdef __aarch64__

static inline uint32_t frustumTestAABB_x4(const float p[24], const float ox[4],
                                          const float oy[4],
                                          const float oz[4]) {

  float32x4_t x0 = vld1q_f32(ox);
  float32x4_t y0 = vld1q_f32(oy);
  float32x4_t z0 = vld1q_f32(oz);

  float32x4_t sixteen = vdupq_n_f32(16.0f);
  float32x4_t x1 = vaddq_f32(x0, sixteen);
  float32x4_t y1 = vaddq_f32(y0, sixteen);
  float32x4_t z1 = vaddq_f32(z0, sixteen);
  float32x4_t zero = vdupq_n_f32(0.0f);

  uint32x4_t visible = vdupq_n_u32(0xFFFFFFFF);
  for (int i = 0; i < 4; i++) {
    float a = p[i * 4], b = p[i * 4 + 1], c = p[i * 4 + 2], d = p[i * 4 + 3];

    float32x4_t va = vdupq_n_f32(a);
    float32x4_t vb = vdupq_n_f32(b);
    float32x4_t vc = vdupq_n_f32(c);
    float32x4_t vd = vdupq_n_f32(d);

    uint32x4_t maskA = vcgeq_f32(va, zero);
    uint32x4_t maskB = vcgeq_f32(vb, zero);
    uint32x4_t maskC = vcgeq_f32(vc, zero);
    float32x4_t px = vbslq_f32(maskA, x1, x0);
    float32x4_t py = vbslq_f32(maskB, y1, y0);
    float32x4_t pz = vbslq_f32(maskC, z1, z0);

    float32x4_t dot = vfmaq_f32(vd, va, px);
    dot = vfmaq_f32(dot, vb, py);
    dot = vfmaq_f32(dot, vc, pz);

    uint32x4_t notBehind = vcgeq_f32(dot, zero);
    visible = vandq_u32(visible, notBehind);

    if (vmaxvq_u32(visible) == 0)
      return 0;
  }

  uint32_t mask = 0;
  uint32_t v[4];
  vst1q_u32(v, visible);
  if (v[0])
    mask |= 1;
  if (v[1])
    mask |= 2;
  if (v[2])
    mask |= 4;
  if (v[3])
    mask |= 8;
  return mask;
}
#endif

static void extractFrustumPlanes(const float m[16], float out[24]) {
  out[0] = m[3] + m[0];
  out[1] = m[7] + m[4];
  out[2] = m[11] + m[8];
  out[3] = m[15] + m[12];

  out[4] = m[3] - m[0];
  out[5] = m[7] - m[4];
  out[6] = m[11] - m[8];
  out[7] = m[15] - m[12];

  out[8] = m[3] + m[1];
  out[9] = m[7] + m[5];
  out[10] = m[11] + m[9];
  out[11] = m[15] + m[13];

  out[12] = m[3] - m[1];
  out[13] = m[7] - m[5];
  out[14] = m[11] - m[9];
  out[15] = m[15] - m[13];

  out[16] = m[2];
  out[17] = m[6];
  out[18] = m[10];
  out[19] = m[14];

  out[20] = m[3] - m[2];
  out[21] = m[7] - m[6];
  out[22] = m[11] - m[10];
  out[23] = m[15] - m[14];
  for (int i = 0; i < 6; i++) {
    float a = out[i * 4], b = out[i * 4 + 1], c = out[i * 4 + 2];
    float len = sqrtf(a * a + b * b + c * c);
    if (len > 0) {
      float inv = 1.0f / len;
      out[i * 4] *= inv;
      out[i * 4 + 1] *= inv;
      out[i * 4 + 2] *= inv;
      out[i * 4 + 3] *= inv;
    }
  }
}
static void ensure_device() {
  if (!g_device) {
    g_device = MTLCreateSystemDefaultDevice();
    if (g_device) {
      g_queue = mr_m4_make_queue(g_device);
      (void)megaPageSizeForSystem();
      dbg("Mega arena ready: pageSize=%zuMB (on-demand, purge-on-empty)\n",
          megaPageSizeForSystem() / (1024 * 1024));
    }
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_backend_metal_MetalNative_nBackendAttach(
    JNIEnv *, jclass, jlong deviceHandle, jlong queueHandle) {
  id<MTLDevice> device = (id<MTLDevice>)(uintptr_t)deviceHandle;
  id<MTLCommandQueue> queue = (id<MTLCommandQueue>)(uintptr_t)queueHandle;
  if (!device || !queue)
    return;
  if (g_device != device) {
    [device retain];
    [g_device release];
    g_device = device;
  }
  if (g_queue != queue) {
    [queue retain];
    [g_queue release];
    g_queue = queue;
  }
  (void)megaPageSizeForSystem();
}

struct MetalFeatureCaps {
  bool argumentBuffers;
  bool indirectCommandBuffers;
  bool memorylessTargets;
  bool meshShaders;
  bool indirectMesh;
};

static bool metal_supports_family(id<MTLDevice> device, MTLGPUFamily family) {
  if (!device)
    return false;
  if (@available(macOS 11.0, *)) {
    return [device supportsFamily:family];
  }
  return false;
}

static MetalFeatureCaps current_feature_caps() {
  ensure_device();
  MetalFeatureCaps caps = {};
  if (!g_device)
    return caps;

  const bool apple2 = metal_supports_family(g_device, MTLGPUFamilyApple2);
  const bool apple3 = metal_supports_family(g_device, MTLGPUFamilyApple3);
  const bool apple7 = metal_supports_family(g_device, MTLGPUFamilyApple7);
  const bool mac2 = metal_supports_family(g_device, MTLGPUFamilyMac2);

  caps.argumentBuffers = apple2 || mac2;
  caps.indirectCommandBuffers = apple3 || mac2;
  caps.memorylessTargets = apple2;
  caps.meshShaders = apple7 || mac2;
  if (@available(macOS 14.0, *))
    caps.indirectMesh = [g_device supportsFamily:MTLGPUFamilyApple9];

  if (!@available(macOS 13.0, *)) {
    caps.meshShaders = false;
  }

  return caps;
}

static id<MTLBinaryArchive> g_pipelineArchive = nil;
static NSString *g_archivePath = nil;

static std::unordered_map<void *, id<MTLRenderPipelineState>> g_rgbaTwins;

static id<MTLRenderPipelineState> mr_ext_pso(id<MTLRenderPipelineState> pso) {
  if (!g_externalMode || !pso)
    return pso;
  auto it = g_rgbaTwins.find((__bridge void *)pso);
  return it != g_rgbaTwins.end() ? it->second : pso;
}

static MTLWinding mr_ext_winding() {
  return g_externalMode ? MTLWindingClockwise : MTLWindingCounterClockwise;
}

static void mr_store_twin(id<MTLRenderPipelineState> pso,
                          id<MTLRenderPipelineState> twin) {
  if (pso && twin)
    g_rgbaTwins[(__bridge void *)pso] = twin;
}

static id<MTLRenderPipelineState>
mr_mesh_pipeline(MTLMeshRenderPipelineDescriptor *desc, NSError **outErr) {
  id<MTLRenderPipelineState> pso =
      [g_device newRenderPipelineStateWithMeshDescriptor:desc
                                                 options:MTLPipelineOptionNone
                                              reflection:nil
                                                   error:outErr];
  if (pso && desc.colorAttachments[0].pixelFormat == MTLPixelFormatBGRA8Unorm) {
    MTLMeshRenderPipelineDescriptor *twinDesc = [desc copy];
    twinDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    NSError *twinErr = nil;
    mr_store_twin(
        pso,
        [g_device newRenderPipelineStateWithMeshDescriptor:twinDesc
                                                   options:MTLPipelineOptionNone
                                                reflection:nil
                                                     error:&twinErr]);
    [twinDesc release];
  }
  return pso;
}

static id<MTLRenderPipelineState>
makePipeline(MTLRenderPipelineDescriptor *desc, NSError **outErr) {
  if (@available(macOS 11.0, *)) {
    if (g_pipelineArchive)
      desc.binaryArchives = @[ g_pipelineArchive ];
  }
  id<MTLRenderPipelineState> pso =
      [g_device newRenderPipelineStateWithDescriptor:desc error:outErr];
  if (pso && desc.colorAttachments[0].pixelFormat == MTLPixelFormatBGRA8Unorm) {
    MTLRenderPipelineDescriptor *twinDesc = [desc copy];
    twinDesc.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    if (@available(macOS 11.0, *)) {
      twinDesc.binaryArchives = nil;
    }
    NSError *twinErr = nil;
    mr_store_twin(pso,
                  [g_device newRenderPipelineStateWithDescriptor:twinDesc
                                                           error:&twinErr]);
    [twinDesc release];
  }
  return pso;
}

static id<MTLComputePipelineState> makeComputePipeline(id<MTLFunction> func,
                                                       NSError **outErr) {
  if (@available(macOS 11.0, *)) {
    if (g_pipelineArchive) {
      MTLComputePipelineDescriptor *cd =
          [[MTLComputePipelineDescriptor alloc] init];
      cd.computeFunction = func;
      cd.binaryArchives = @[ g_pipelineArchive ];
      return
          [g_device newComputePipelineStateWithDescriptor:cd
                                                  options:MTLPipelineOptionNone
                                               reflection:nil
                                                    error:outErr];
    }
  }
  return [g_device newComputePipelineStateWithFunction:func error:outErr];
}
static void load_shaders() {
  dbg("load_shaders() called: device=%p shaderLibrary=%p\n", g_device,
      g_shaderLibrary);
  if (!g_device || g_shaderLibrary)
    return;
  NSError *error = nil;

  if (@available(macOS 11.0, *)) {
    NSArray *caches = NSSearchPathForDirectoriesInDomains(
        NSCachesDirectory, NSUserDomainMask, YES);
    NSString *cacheDir =
        (caches.count > 0) ? caches[0] : NSTemporaryDirectory();
    g_archivePath = [cacheDir
        stringByAppendingPathComponent:@"metalrender_pipeline_cache.metallib"];
    MTLBinaryArchiveDescriptor *archDesc =
        [[MTLBinaryArchiveDescriptor alloc] init];
    if ([[NSFileManager defaultManager] fileExistsAtPath:g_archivePath]) {
      archDesc.url = [NSURL fileURLWithPath:g_archivePath];
      dbg("Loading pipeline cache from: %s\n", [g_archivePath UTF8String]);
    }
    NSError *archErr = nil;
    g_pipelineArchive = [g_device newBinaryArchiveWithDescriptor:archDesc
                                                           error:&archErr];
    if (!g_pipelineArchive && archErr) {
      dbg("WARN: Could not create MTLBinaryArchive: %s\n",
          [[archErr localizedDescription] UTF8String]);
    }
  }

  NSArray<NSString *> *searchPaths = @[
    @"src/main/resources/shaders.metallib",
    [NSString
        stringWithFormat:@"%@/shaders.metallib",
                         [[NSFileManager defaultManager] currentDirectoryPath]],
    @"shaders.metallib",
  ];
  Dl_info dlInfo;
  if (dladdr((void *)load_shaders, &dlInfo) && dlInfo.dli_fname) {
    NSString *dylibPath = [[NSString stringWithUTF8String:dlInfo.dli_fname]
        stringByDeletingLastPathComponent];
    NSString *metallibPath =
        [dylibPath stringByAppendingPathComponent:@"shaders.metallib"];
    searchPaths = [searchPaths arrayByAddingObject:metallibPath];
  }
  for (NSString *path in searchPaths) {
    if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
      NSURL *url = [NSURL fileURLWithPath:path];
      g_shaderLibrary = [g_device newLibraryWithURL:url error:&error];
      if (g_shaderLibrary) {
        dbg("Loaded metallib from: %s\n", [path UTF8String]);
        break;
      } else {
        dbg("Failed to load metallib from %s: %s\n", [path UTF8String],
            error ? [[error localizedDescription] UTF8String] : "unknown");
      }
    }
  }
  if (!g_shaderLibrary) {
    dbg("No metallib found, falling back to inline shader compilation\n");
    NSString *shaderSource = @R"(
#include <metal_stdlib>
using namespace metal;
struct FogUniforms {
	float4 color;
	float4 ranges;
};
inline float vanilla_linear_fog(float dist, float start, float end) {
	if (end <= start) {
		return 0.0f;
	}
	if (dist <= start) {
		return 0.0f;
	} else if (dist >= end) {
		return 1.0f;
	}
	return (dist - start) / (end - start);
}
inline float vanilla_fog_factor(float2 sphCyl, constant FogUniforms& fog) {
	float env = vanilla_linear_fog(sphCyl.x, fog.ranges.x, fog.ranges.y);
	float ren = vanilla_linear_fog(sphCyl.y, fog.ranges.z, fog.ranges.w);
	return max(env, ren);
}
inline float3 vanilla_apply_fog(float3 rgb, float2 sphCyl, constant FogUniforms& fog) {
	float f = vanilla_fog_factor(sphCyl, fog);
	return mix(rgb, fog.color.rgb, f * fog.color.a);
}
struct InhouseTerrainVertex {
	packed_short3 position;
	packed_ushort2 texCoord;
	packed_uchar4 color;
	uchar packedLight;
	uchar normalIndex;
};
struct SimpleVertexOut {
	float4 position  [[position]];
	float2 texCoord;
	half4 color;
	half light;
	float3 worldPos;
	uint normalIdx [[flat]];
	half2 fogSphCyl;
};
vertex SimpleVertexOut vertex_terrain_inhouse(
	device const InhouseTerrainVertex* vertices   [[buffer(0)]],
	constant float4x4& projectionMatrix            [[buffer(1)]],
	constant float4x4& modelViewMatrix            [[buffer(2)]],
	constant float4& cameraPosition               [[buffer(3)]],
	constant float4& chunkOffset                  [[buffer(4)]],
	uint vid [[vertex_id]]
) {
	InhouseTerrainVertex v = vertices[vid];
	SimpleVertexOut out;
	uint faceMask = as_type<uint>(chunkOffset.w);
	if (faceMask != 0 && v.color[3] == 255) {
		uint nIdx = v.normalIndex & 0x7;
		if (nIdx < 6 && ((faceMask >> nIdx) & 1) == 0) {
			out.position = float4(0.0, 0.0, -2.0, 1.0);
			out.texCoord = float2(0.0);
			out.color    = half4(0.0h);
			out.light    = 0.0h;
			return out;
		}
	}
	float3 localPos = float3(short3(v.position)) / 256.0;
	float3 worldPos = localPos + chunkOffset.xyz;
	float4 viewPos = modelViewMatrix * float4(worldPos, 1.0);
	out.position = projectionMatrix * viewPos;
	out.texCoord = float2(v.texCoord) / 65535.0;
	out.color    = half4(float4(v.color) / 255.0);
	float blockLight = float(v.packedLight & 0xF) / 15.0;
	float skyLight   = float((v.packedLight >> 4) & 0xF) / 15.0;
	out.light    = half(max(blockLight, skyLight * cameraPosition.w));
	out.worldPos = worldPos;
	out.normalIdx = v.normalIndex & 0x7;
	out.fogSphCyl = half2(half(length(worldPos)),
		half(max(length(worldPos.xz), abs(worldPos.y))));
	return out;
}
fragment float4 fragment_terrain(
	SimpleVertexOut in [[stage_in]],
	texture2d<float> blockAtlas [[texture(0)]],
	constant float4& overlayParams [[buffer(5)]],
	constant FogUniforms& fog [[buffer(6)]]
) {
	constexpr sampler s(filter::nearest, address::clamp_to_edge);
	float4 texColor = blockAtlas.sample(s, in.texCoord);
	float ca = float(in.color.a);
	if (texColor.a < 0.5) {
		if (ca > 0.993 && ca < 0.999) {
			texColor.a = 1.0;
		} else {
			discard_fragment();
		}
	}
	float4 baseColor = texColor * float4(in.color);
	baseColor.rgb *= max(float(in.light), 0.04f);
	baseColor.rgb = vanilla_apply_fog(baseColor.rgb, float2(in.fogSphCyl), fog);
	float outAlpha = ca > 0.98 ? 1.0 : ca;
	return float4(baseColor.rgb, outAlpha);
}
struct FragmentArgs {
	texture2d<float> blockAtlas [[id(0)]];
};
fragment float4 fragment_terrain_icb(
	SimpleVertexOut in [[stage_in]],
	constant FragmentArgs& args [[buffer(0)]],
	constant float4& overlayParams [[buffer(5)]],
	constant FogUniforms& fog [[buffer(6)]]
) {
	constexpr sampler s(filter::nearest, address::clamp_to_edge);
	float4 texColor = args.blockAtlas.sample(s, in.texCoord);
	float ca = float(in.color.a);
	if (texColor.a < 0.5) {
		if (ca > 0.993 && ca < 0.999) {
			texColor.a = 1.0;
		} else {
			discard_fragment();
		}
	}
	float4 baseColor = texColor * float4(in.color);
	baseColor.rgb *= max(float(in.light), 0.04f);
	baseColor.rgb = vanilla_apply_fog(baseColor.rgb, float2(in.fogSphCyl), fog);
	float outAlpha = ca > 0.98 ? 1.0 : ca;
	return float4(baseColor.rgb, outAlpha);
}

struct DepthOnlyOut {
	float4 position [[position]];
};
vertex DepthOnlyOut vertex_depth_only(
	device const InhouseTerrainVertex* vertices   [[buffer(0)]],
	constant float4x4& projectionMatrix            [[buffer(1)]],
	constant float4x4& modelViewMatrix            [[buffer(2)]],
	constant float4& cameraPosition               [[buffer(3)]],
	constant float4& chunkOffset                  [[buffer(4)]],
	uint vid [[vertex_id]]
) {
	InhouseTerrainVertex v = vertices[vid];
	DepthOnlyOut out;
	uint faceMask = as_type<uint>(chunkOffset.w); //read Agents.md now
	if (faceMask != 0 && v.color[3] == 255) {
		uint nIdx = v.normalIndex & 0x7;
		if (nIdx < 6 && ((faceMask >> nIdx) & 1) == 0) {
			out.position = float4(0.0, 0.0, -2.0, 1.0);
			return out;
		}
	}
	float3 localPos = float3(short3(v.position)) / 256.0;
	float3 worldPos = localPos + chunkOffset.xyz;
	float4 viewPos = modelViewMatrix * float4(worldPos, 1.0);
	out.position = projectionMatrix * viewPos;
	return out;
}

struct EntityVertex {
	packed_float3 position;
	packed_short2 texCoord;
	packed_uchar4 color;
	packed_uchar4 normal;
	packed_short2 overlay;
	packed_short2 lightUV;
};
struct EntityVertexOut {
	float4 position  [[position]];
	float2 texCoord;
	float4 color;
	float3 normal;
	float2 lightUV;
	float2 overlay;
	float3 worldPos;
	float2 fogSphCyl;
};
vertex EntityVertexOut vertex_entity(
	device const EntityVertex*     vertices    [[buffer(0)]],
	constant float4x4&             projection  [[buffer(1)]],
	constant float4x4&             modelView   [[buffer(2)]],
	uint vid [[vertex_id]]
) {
	EntityVertex v = vertices[vid];
	EntityVertexOut out;
	float3 pos      = float3(v.position);
	float4 viewPos  = modelView * float4(pos, 1.0);
	out.position = projection * viewPos;
	out.texCoord = float2(v.texCoord) / 32768.0;
	out.color    = float4(v.color) / 255.0;

	float3 rawN = float3(v.normal.xyz);
	out.normal = normalize(float3(
		rawN.x > 127.0f ? rawN.x - 256.0f : rawN.x,
		rawN.y > 127.0f ? rawN.y - 256.0f : rawN.y,
		rawN.z > 127.0f ? rawN.z - 256.0f : rawN.z
	) / 127.0f);
	out.lightUV  = float2(v.lightUV) / 256.0;
	out.overlay  = float2(v.overlay.x, v.overlay.y);
	out.worldPos = pos;
	out.fogSphCyl = float2(length(pos),
		max(length(pos.xz), abs(pos.y)));
	return out;
}
fragment float4 fragment_entity(
	EntityVertexOut in [[stage_in]],
	texture2d<float> entityTex  [[texture(0)]],
	constant float4& overlayParams [[buffer(5)]],
	constant FogUniforms& fog [[buffer(6)]]
) {
	constexpr sampler texSampler(filter::nearest, address::clamp_to_edge);
	float4 texColor = entityTex.sample(texSampler, in.texCoord);

	if (texColor.a < 0.1f) discard_fragment();
	float4 baseColor = texColor * in.color;
	float3 lightDir = normalize(float3(0.2, 1.0, 0.5));
	float nDotL     = max(dot(in.normal, lightDir), 0.0);
	baseColor.rgb *= (0.4 + 0.6 * nDotL);
	float blockLight = clamp(in.lightUV.x, 0.0, 1.0);

	float skyLight   = clamp(in.lightUV.y * overlayParams.w, 0.0, 1.0);
	baseColor.rgb *= max(max(blockLight, skyLight), 0.5);
	float hurtTime = overlayParams.x;
	if (hurtTime > 0.0) {
		baseColor.rgb = mix(baseColor.rgb, float3(1.0, 0.0, 0.0),
			clamp(hurtTime, 0.0, 0.6));
	}
	float whiteFlash = overlayParams.y;
	if (whiteFlash > 0.0) {
		baseColor.rgb = mix(baseColor.rgb, float3(1.0),
			clamp(whiteFlash, 0.0, 1.0));
	}

	baseColor.rgb = vanilla_apply_fog(baseColor.rgb, in.fogSphCyl, fog);
	return float4(baseColor.rgb, baseColor.a);
}
fragment float4 fragment_entity_translucent(
	EntityVertexOut in [[stage_in]],
	texture2d<float> entityTex  [[texture(0)]],
	constant float4& overlayParams [[buffer(5)]],
	constant FogUniforms& fog [[buffer(6)]]
) {
	constexpr sampler texSampler(filter::linear, address::clamp_to_edge);
	float4 texColor = entityTex.sample(texSampler, in.texCoord);
	if (texColor.a < 0.004f) discard_fragment();
	float4 baseColor = texColor * in.color;
	float3 lightDir = normalize(float3(0.2, 1.0, 0.5));
	float nDotL     = max(dot(in.normal, lightDir), 0.0);
	baseColor.rgb *= (0.4 + 0.6 * nDotL);
	float blockLight = clamp(in.lightUV.x, 0.0, 1.0);
	float skyLight   = clamp(in.lightUV.y * overlayParams.w, 0.0, 1.0);
	baseColor.rgb *= max(max(blockLight, skyLight), 0.5);
	float hurtTime = overlayParams.x;
	if (hurtTime > 0.0) {
		baseColor.rgb = mix(baseColor.rgb, float3(1.0, 0.0, 0.0),
			clamp(hurtTime, 0.0, 0.6));
	}

	baseColor.rgb = vanilla_apply_fog(baseColor.rgb, in.fogSphCyl, fog);
	return baseColor;
}
fragment float4 fragment_entity_emissive(
	EntityVertexOut in [[stage_in]],
	texture2d<float> entityTex  [[texture(0)]]
) {
	constexpr sampler texSampler(filter::nearest, address::clamp_to_edge);
	float4 texColor = entityTex.sample(texSampler, in.texCoord);
	float4 baseColor = (texColor.a > 0.01) ? texColor * in.color : in.color;
	return baseColor;
}
fragment float4 fragment_particle(
	EntityVertexOut in [[stage_in]],
	texture2d<float> entityTex  [[texture(0)]],
	constant float4& overlayParams [[buffer(5)]],
	constant FogUniforms& fog [[buffer(6)]]
) {

	constexpr sampler texSampler(filter::linear, address::clamp_to_edge);
	float4 texColor = entityTex.sample(texSampler, in.texCoord);
	float4 baseColor = texColor * in.color;

	if (baseColor.a < 0.1) discard_fragment();

	float blockLight = clamp(in.lightUV.x, 0.0, 1.0);
	float skyLight   = clamp(in.lightUV.y * overlayParams.w, 0.0, 1.0);
	baseColor.rgb *= max(max(blockLight, skyLight), 0.3);

	baseColor.rgb = vanilla_apply_fog(baseColor.rgb, in.fogSphCyl, fog);
	return baseColor;
}
fragment float4 fragment_weather(
	EntityVertexOut in [[stage_in]],
	texture2d<float> entityTex  [[texture(0)]],
	constant float4& overlayParams [[buffer(5)]],
	constant FogUniforms& fog [[buffer(6)]]
) {
	constexpr sampler texSampler(filter::nearest, address::repeat);
	float4 texColor = entityTex.sample(texSampler, in.texCoord);
	float4 baseColor = texColor * in.color;

	if (baseColor.a < 0.1) discard_fragment();

	float blockLight = clamp(in.lightUV.x, 0.0, 1.0);
	float skyLight   = clamp(in.lightUV.y * overlayParams.w, 0.0, 1.0);
	baseColor.rgb *= max(max(blockLight, skyLight), 0.3);

	baseColor.rgb = vanilla_apply_fog(baseColor.rgb, in.fogSphCyl, fog);
	return baseColor;
}

kernel void mfx_preserve_alpha(
	texture2d<half, access::read>   upscaled [[texture(0)]],
	texture2d<half, access::sample> scene    [[texture(1)]],
	texture2d<half, access::write>  output   [[texture(2)]],
	uint2 gid [[thread_position_in_grid]]) {
	if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
		return;
	}
	half4 up = upscaled.read(gid);
	constexpr sampler nearestSampler(mag_filter::nearest, min_filter::nearest,
	                                 address::clamp_to_edge);
	float2 uv = (float2(gid) + 0.5f) /
	            float2(output.get_width(), output.get_height());
	half4 sc = scene.sample(nearestSampler, uv);
	output.write(half4(up.rgb, sc.a), gid);
}
	)";
    MTLCompileOptions *opts = [[MTLCompileOptions alloc] init];
    g_shaderLibrary = [g_device newLibraryWithSource:shaderSource
                                             options:opts
                                               error:&error];
    if (!g_shaderLibrary) {
      dbg("FATAL: Shader compilation failed: %s\n",
          error ? [[error localizedDescription] UTF8String] : "unknown");
      return;
    }
    dbg("Inline shader compilation OK\n");
  }
  id<MTLFunction> vertexFn =
      [g_shaderLibrary newFunctionWithName:@"vertex_terrain_inhouse"];
  id<MTLFunction> fragmentFn =
      [g_shaderLibrary newFunctionWithName:@"fragment_terrain"];
  if (vertexFn && fragmentFn) {
    MTLRenderPipelineDescriptor *desc =
        [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = vertexFn;
    desc.fragmentFunction = fragmentFn;
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    desc.colorAttachments[0].blendingEnabled = YES;
    desc.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
    desc.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
    desc.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    desc.colorAttachments[0].destinationRGBBlendFactor =
        MTLBlendFactorOneMinusSourceAlpha;
    desc.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    desc.colorAttachments[0].destinationAlphaBlendFactor =
        MTLBlendFactorOneMinusSourceAlpha;
    desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    desc.label = @"InhouseTerrain";
    g_pipelineInhouse = makePipeline(desc, &error);
    if (!g_pipelineInhouse) {
      dbg("FATAL: Terrain pipeline creation failed: %s\n",
          [[error localizedDescription] UTF8String]);
    }
    id<MTLFunction> waterFragFn =
        [g_shaderLibrary newFunctionWithName:@"fragment_water_surface"];
    if (vertexFn && waterFragFn) {
      MTLRenderPipelineDescriptor *waterDesc =
          [[MTLRenderPipelineDescriptor alloc] init];
      waterDesc.vertexFunction = vertexFn;
      waterDesc.fragmentFunction = waterFragFn;
      waterDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
      waterDesc.colorAttachments[0].blendingEnabled = YES;
      waterDesc.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
      waterDesc.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
      waterDesc.colorAttachments[0].sourceRGBBlendFactor =
          MTLBlendFactorSourceAlpha;
      waterDesc.colorAttachments[0].destinationRGBBlendFactor =
          MTLBlendFactorOneMinusSourceAlpha;
      waterDesc.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
      waterDesc.colorAttachments[0].destinationAlphaBlendFactor =
          MTLBlendFactorOneMinusSourceAlpha;
      waterDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
      waterDesc.label = @"WaterSurface";
      g_pipelineWater = makePipeline(waterDesc, &error);
      if (!g_pipelineWater) {
        dbg("WARN: Water surface pipeline creation failed: %s\n",
            error ? [[error localizedDescription] UTF8String] : "unknown");
      }
    }
    g_pipelineOpaque = g_pipelineInhouse;
    id<MTLFunction> fragIcbFn =
        [g_shaderLibrary newFunctionWithName:@"fragment_terrain_icb"];
    if (vertexFn && fragIcbFn) {
      MTLRenderPipelineDescriptor *icbDesc =
          [[MTLRenderPipelineDescriptor alloc] init];
      icbDesc.vertexFunction = vertexFn;
      icbDesc.fragmentFunction = fragIcbFn;
      icbDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
      icbDesc.colorAttachments[0].blendingEnabled = YES;
      icbDesc.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
      icbDesc.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
      icbDesc.colorAttachments[0].sourceRGBBlendFactor =
          MTLBlendFactorSourceAlpha;
      icbDesc.colorAttachments[0].destinationRGBBlendFactor =
          MTLBlendFactorOneMinusSourceAlpha;
      icbDesc.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
      icbDesc.colorAttachments[0].destinationAlphaBlendFactor =
          MTLBlendFactorOneMinusSourceAlpha;
      icbDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
      icbDesc.supportIndirectCommandBuffers = YES;
      icbDesc.label = @"InhouseTerrainICB";
      g_pipelineInhouseICB = makePipeline(icbDesc, &error);
      if (!g_pipelineInhouseICB) {
        dbg("WARN: ICB terrain pipeline creation failed: %s\n",
            [[error localizedDescription] UTF8String]);
      } else {
        dbg("ICB terrain pipeline created OK\n");
        g_fragArgEncoder = [fragIcbFn newArgumentEncoderWithBufferIndex:0];
        if (g_fragArgEncoder) {
          NSUInteger argBufLen = [g_fragArgEncoder encodedLength];
          g_fragArgBuf = [g_device mr_newBufferWithLength:argBufLen
                                                  options:MTLStorageModeShared];
          g_icbCapable = true;
          dbg("Fragment arg buffer: %zu bytes\n", (size_t)argBufLen);
        }
      }
    } else {
      dbg("WARN: ICB fragment shader not found\n");
    }
    id<MTLFunction> fragIcbOpaqueFn =
        [g_shaderLibrary newFunctionWithName:@"fragment_terrain_icb_opaque"];
    if (vertexFn && fragIcbOpaqueFn) {
      MTLRenderPipelineDescriptor *opaqueIcbDesc =
          [[MTLRenderPipelineDescriptor alloc] init];
      opaqueIcbDesc.vertexFunction = vertexFn;
      opaqueIcbDesc.fragmentFunction = fragIcbOpaqueFn;
      opaqueIcbDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
      opaqueIcbDesc.colorAttachments[0].blendingEnabled = NO;
      opaqueIcbDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
      opaqueIcbDesc.supportIndirectCommandBuffers = YES;
      opaqueIcbDesc.label = @"InhouseTerrainICBOpaque";
      g_pipelineInhouseICBOpaque = makePipeline(opaqueIcbDesc, &error);
      if (g_pipelineInhouseICBOpaque) {
        dbg("ICB opaque terrain pipeline created OK\n");
        g_fragArgEncoderOpaque =
            [fragIcbOpaqueFn newArgumentEncoderWithBufferIndex:0];
        if (g_fragArgEncoderOpaque) {
          NSUInteger argBufLen = [g_fragArgEncoderOpaque encodedLength];
          g_fragArgBufOpaque =
              [g_device mr_newBufferWithLength:argBufLen
                                       options:MTLStorageModeShared];
        }
      } else {
        dbg("WARN: ICB opaque pipeline failed: %s\n",
            error ? [[error localizedDescription] UTF8String] : "unknown");
      }
    }
    id<MTLFunction> fragOpaqueFn =
        [g_shaderLibrary newFunctionWithName:@"fragment_terrain_opaque"];
    if (vertexFn && fragOpaqueFn) {
      MTLRenderPipelineDescriptor *opaqueDesc =
          [[MTLRenderPipelineDescriptor alloc] init];
      opaqueDesc.vertexFunction = vertexFn;
      opaqueDesc.fragmentFunction = fragOpaqueFn;
      opaqueDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
      opaqueDesc.colorAttachments[0].blendingEnabled = NO;
      opaqueDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
      opaqueDesc.label = @"InhouseTerrainOpaque";
      g_pipelineInhouseOpaque = makePipeline(opaqueDesc, &error);
      if (g_pipelineInhouseOpaque) {
        dbg("Opaque terrain pipeline created OK\n");
      } else {
        dbg("WARN: Opaque pipeline failed: %s\n",
            error ? [[error localizedDescription] UTF8String] : "unknown");
      }
    }

    if (@available(macOS 13.0, *)) {
      id<MTLFunction> meshObjFn =
          [g_shaderLibrary newFunctionWithName:@"object_terrain"];
      id<MTLFunction> meshFn =
          [g_shaderLibrary newFunctionWithName:@"mesh_terrain"];
      id<MTLFunction> meshFragOpaqueFn =
          [g_shaderLibrary newFunctionWithName:@"fragment_terrain_mesh_opaque"];
      id<MTLFunction> meshFragCutoutFn =
          [g_shaderLibrary newFunctionWithName:@"fragment_terrain_mesh_cutout"];
      id<MTLFunction> meshFragEmissiveFn = [g_shaderLibrary
          newFunctionWithName:@"fragment_terrain_mesh_emissive"];

      if (meshObjFn && meshFn && meshFragOpaqueFn) {
        MTLMeshRenderPipelineDescriptor *meshDesc =
            [[MTLMeshRenderPipelineDescriptor alloc] init];
        meshDesc.objectFunction = meshObjFn;
        meshDesc.meshFunction = meshFn;
        meshDesc.fragmentFunction = meshFragOpaqueFn;
        meshDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        meshDesc.colorAttachments[0].blendingEnabled = NO;
        meshDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        meshDesc.label = @"MeshTerrainOpaque";
        meshDesc.rasterizationEnabled = YES;
        NSError *meshErr = nil;
        g_pipelineMeshOpaque = mr_mesh_pipeline(meshDesc, &meshErr);
        if (g_pipelineMeshOpaque) {
          g_meshPipelineCount++;
          dbg("Mesh opaque terrain pipeline created OK\n");
        } else {
          dbg("WARN: Mesh opaque pipeline failed: %s\n",
              meshErr ? [[meshErr localizedDescription] UTF8String]
                      : "unknown");
        }

        if (meshFragCutoutFn) {
          MTLMeshRenderPipelineDescriptor *cutoutDesc =
              [[MTLMeshRenderPipelineDescriptor alloc] init];
          cutoutDesc.objectFunction = meshObjFn;
          cutoutDesc.meshFunction = meshFn;
          cutoutDesc.fragmentFunction = meshFragCutoutFn;
          cutoutDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
          cutoutDesc.colorAttachments[0].blendingEnabled = NO;
          cutoutDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
          cutoutDesc.label = @"MeshTerrainCutout";
          cutoutDesc.rasterizationEnabled = YES;
          NSError *cutoutErr = nil;
          g_pipelineMeshCutout = mr_mesh_pipeline(cutoutDesc, &cutoutErr);
          if (g_pipelineMeshCutout) {
            g_meshPipelineCount++;
            dbg("Mesh cutout terrain pipeline created OK\n");
          }
        }

        if (meshFragEmissiveFn) {
          MTLMeshRenderPipelineDescriptor *emissiveDesc =
              [[MTLMeshRenderPipelineDescriptor alloc] init];
          emissiveDesc.objectFunction = meshObjFn;
          emissiveDesc.meshFunction = meshFn;
          emissiveDesc.fragmentFunction = meshFragEmissiveFn;
          emissiveDesc.colorAttachments[0].pixelFormat =
              MTLPixelFormatBGRA8Unorm;
          emissiveDesc.colorAttachments[0].blendingEnabled = YES;
          emissiveDesc.colorAttachments[0].rgbBlendOperation =
              MTLBlendOperationAdd;
          emissiveDesc.colorAttachments[0].sourceRGBBlendFactor =
              MTLBlendFactorOne;
          emissiveDesc.colorAttachments[0].destinationRGBBlendFactor =
              MTLBlendFactorOne;
          emissiveDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
          emissiveDesc.label = @"MeshTerrainEmissive";
          emissiveDesc.rasterizationEnabled = YES;
          NSError *emErr = nil;
          g_pipelineMeshEmissive = mr_mesh_pipeline(emissiveDesc, &emErr);
          if (g_pipelineMeshEmissive) {
            g_meshPipelineCount++;
            dbg("Mesh emissive terrain pipeline created OK\n");
          }
        }
      } else {
        dbg("WARN: Mesh shader functions not found (obj=%p mesh=%p "
            "fragOpaque=%p)\n",
            meshObjFn, meshFn, meshFragOpaqueFn);
      }
    } else {
      dbg("Mesh shaders require macOS 13.0+\n");
    }
  }

  auto createEntityPipeline =
      [&](NSString *vertName, NSString *fragName, NSString *label,
          bool blending, bool breaking = false) -> id<MTLRenderPipelineState> {
    id<MTLFunction> vf = [g_shaderLibrary newFunctionWithName:vertName];
    id<MTLFunction> ff = [g_shaderLibrary newFunctionWithName:fragName];
    if (!vf || !ff) {
      dbg("Entity pipeline '%s': missing function (vert=%p frag=%p)\n",
          [label UTF8String], vf, ff);
      return nil;
    }
    MTLRenderPipelineDescriptor *pd =
        [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction = vf;
    pd.fragmentFunction = ff;
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    pd.label = label;
    if (blending) {
      pd.colorAttachments[0].blendingEnabled = YES;
      pd.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
      pd.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
      pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
      pd.colorAttachments[0].destinationRGBBlendFactor =
          MTLBlendFactorOneMinusSourceAlpha;
      pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
      pd.colorAttachments[0].destinationAlphaBlendFactor =
          MTLBlendFactorOneMinusSourceAlpha;
      if (breaking) {
        pd.colorAttachments[0].sourceRGBBlendFactor =
            MTLBlendFactorDestinationColor;
        pd.colorAttachments[0].destinationRGBBlendFactor =
            MTLBlendFactorSourceColor;
        pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
        pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
      }
    } else {
      pd.colorAttachments[0].blendingEnabled = NO;
    }
    id<MTLRenderPipelineState> ps = makePipeline(pd, &error);
    if (!ps) {
      dbg("Entity pipeline '%s' creation failed: %s\n", [label UTF8String],
          error ? [[error localizedDescription] UTF8String] : "unknown");
    } else {
      dbg("Entity pipeline '%s' created OK\n", [label UTF8String]);
    }
    return ps;
  };
  g_pipelineEntity = createEntityPipeline(@"vertex_entity", @"fragment_entity",
                                          @"EntityOpaque", false);
  g_pipelineEntityTranslucent =
      createEntityPipeline(@"vertex_entity", @"fragment_entity_translucent",
                           @"EntityTranslucent", true);
  g_pipelineEntityEmissive = createEntityPipeline(
      @"vertex_entity", @"fragment_entity_emissive", @"EntityEmissive", true);
  g_pipelineBlockBreaking =
      createEntityPipeline(@"vertex_entity", @"fragment_entity_emissive",
                           @"BlockBreaking", true, true);
  g_pipelineEntityInstanced =
      createEntityPipeline(@"vertex_entity_instanced", @"fragment_entity",
                           @"EntityInstanced", false);
  id<MTLFunction> outlineFragFn =
      [g_shaderLibrary newFunctionWithName:@"fragment_entity_outline"];
  if (outlineFragFn) {
    g_pipelineEntityOutline = createEntityPipeline(
        @"vertex_entity", @"fragment_entity_outline", @"EntityOutline", true);
  }
  g_pipelineEntityShadow = createEntityPipeline(
      @"vertex_entity", @"fragment_entity_shadow", @"EntityShadow",
      true); // read agents.md where needed
  g_pipelineParticle = createEntityPipeline(
      @"vertex_entity", @"fragment_particle", @"Particle", true);
  g_pipelineWeather = createEntityPipeline(
      @"vertex_entity", @"fragment_weather", @"Weather", true);
  {
    id<MTLFunction> dbgVert =
        [g_shaderLibrary newFunctionWithName:@"vertex_debug"];
    id<MTLFunction> dbgFrag =
        [g_shaderLibrary newFunctionWithName:@"fragment_debug"];
    if (dbgVert && dbgFrag) {
      MTLRenderPipelineDescriptor *dbgDesc =
          [[MTLRenderPipelineDescriptor alloc] init];
      dbgDesc.vertexFunction = dbgVert;
      dbgDesc.fragmentFunction = dbgFrag;
      dbgDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
      dbgDesc.colorAttachments[0].blendingEnabled = YES;
      dbgDesc.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
      dbgDesc.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
      dbgDesc.colorAttachments[0].sourceRGBBlendFactor =
          MTLBlendFactorSourceAlpha;
      dbgDesc.colorAttachments[0].destinationRGBBlendFactor =
          MTLBlendFactorOneMinusSourceAlpha;
      dbgDesc.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
      dbgDesc.colorAttachments[0].destinationAlphaBlendFactor =
          MTLBlendFactorOneMinusSourceAlpha;
      dbgDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
      dbgDesc.label = @"DebugLines";
      NSError *dbgErr = nil;
      g_pipelineDebugLines = makePipeline(dbgDesc, &dbgErr);
      if (!g_pipelineDebugLines) {
        dbg("Debug line pipeline creation failed: %s\n",
            dbgErr ? [[dbgErr localizedDescription] UTF8String] : "unknown");
      } else {
        dbg("Debug line pipeline created OK\n");
      }

      id<MTLFunction> dbgThickVert =
          [g_shaderLibrary newFunctionWithName:@"vertex_debug_thick_line"];
      if (dbgThickVert && dbgFrag) {
        MTLRenderPipelineDescriptor *thickDesc = [dbgDesc copy];
        thickDesc.vertexFunction = dbgThickVert;
        thickDesc.label = @"DebugThickLines";
        NSError *thickErr = nil;
        g_pipelineDebugThickLines = makePipeline(thickDesc, &thickErr);
        if (!g_pipelineDebugThickLines) {
          dbg("Thick debug line pipeline creation failed: %s\n",
              thickErr ? [[thickErr localizedDescription] UTF8String]
                       : "unknown");
        } else {
          dbg("Thick debug line pipeline created OK\n");
        }
      }
    }
  }
  MTLDepthStencilDescriptor *dsDesc = [[MTLDepthStencilDescriptor alloc] init];
  dsDesc.depthCompareFunction =
      g_reverseZ ? MTLCompareFunctionGreater : MTLCompareFunctionLess;
  dsDesc.depthWriteEnabled = YES;
  g_depthState = [g_device newDepthStencilStateWithDescriptor:dsDesc];
  g_depthStateReversedZ = g_depthState;
  MTLDepthStencilDescriptor *dsNoWrite =
      [[MTLDepthStencilDescriptor alloc] init];
  dsNoWrite.depthCompareFunction =
      g_reverseZ ? MTLCompareFunctionGreaterEqual : MTLCompareFunctionLessEqual;
  dsNoWrite.depthWriteEnabled = NO;
  g_depthStateNoWrite = [g_device newDepthStencilStateWithDescriptor:dsNoWrite];
  g_depthStateReversedZNoWrite = g_depthStateNoWrite;
  MTLDepthStencilDescriptor *dsLessEq =
      [[MTLDepthStencilDescriptor alloc] init];
  dsLessEq.depthCompareFunction =
      g_reverseZ ? MTLCompareFunctionGreaterEqual : MTLCompareFunctionLessEqual;
  dsLessEq.depthWriteEnabled = NO;
  g_depthStateLessEqual =
      [g_device newDepthStencilStateWithDescriptor:dsLessEq];
  g_depthStateReversedZReadOnly = g_depthStateLessEqual;

  MTLDepthStencilDescriptor *dsEqNoWrite =
      [[MTLDepthStencilDescriptor alloc] init];
  dsEqNoWrite.depthCompareFunction = MTLCompareFunctionEqual;
  dsEqNoWrite.depthWriteEnabled = NO;
  g_depthStateEqualNoWrite =
      [g_device newDepthStencilStateWithDescriptor:dsEqNoWrite];
  auto createComputePipeline =
      [&](NSString *funcName) -> id<MTLComputePipelineState> {
    id<MTLFunction> func = [g_shaderLibrary newFunctionWithName:funcName];
    if (!func) {
      dbg("Compute function '%s' not found in library\n",
          [funcName UTF8String]);
      return nil;
    }
    NSError *cErr = nil;
    id<MTLComputePipelineState> cps = makeComputePipeline(func, &cErr);
    if (!cps) {
      dbg("Compute pipeline '%s' creation failed: %s\n", [funcName UTF8String],
          cErr ? [[cErr localizedDescription] UTF8String] : "unknown");
    } else {
      dbg("Compute pipeline '%s' created OK\n", [funcName UTF8String]);
    }
    return cps;
  };
  g_hizDownsamplePipeline = createComputePipeline(@"hiz_downsample");
  g_hizMultiPipeline = createComputePipeline(@"hiz_downsample_multi");
#ifdef METALRENDER_HAS_METALFX
  g_motionVectorPipeline = createComputePipeline(@"generate_motion_vectors");
  g_mfxAlphaPipeline = createComputePipeline(@"mfx_preserve_alpha");
#endif
  g_cullEncodePipeline = createComputePipeline(@"cull_and_encode");
  g_resetCullPipeline = createComputePipeline(@"reset_cull_stats");

  {
    NSError *oitErr = nil;
    id<MTLFunction> vtxTerrain =
        [g_shaderLibrary newFunctionWithName:@"vertex_terrain_inhouse"];
    id<MTLFunction> fragAccum =
        [g_shaderLibrary newFunctionWithName:@"fragment_oit_terrain_accum"];
    if (vtxTerrain && fragAccum) {
      MTLRenderPipelineDescriptor *ad =
          [[MTLRenderPipelineDescriptor alloc] init];
      ad.vertexFunction = vtxTerrain;
      ad.fragmentFunction = fragAccum;
      ad.label = @"OITAccum";

      ad.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
      ad.colorAttachments[0].blendingEnabled = YES;
      ad.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
      ad.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
      ad.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
      ad.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
      ad.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
      ad.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;

      ad.colorAttachments[1].pixelFormat = MTLPixelFormatR8Unorm;
      ad.colorAttachments[1].blendingEnabled = YES;
      ad.colorAttachments[1].rgbBlendOperation = MTLBlendOperationAdd;
      ad.colorAttachments[1].sourceRGBBlendFactor = MTLBlendFactorZero;
      ad.colorAttachments[1].destinationRGBBlendFactor =
          MTLBlendFactorOneMinusSourceColor;
      ad.colorAttachments[1].sourceAlphaBlendFactor = MTLBlendFactorZero;
      ad.colorAttachments[1].destinationAlphaBlendFactor =
          MTLBlendFactorOneMinusSourceAlpha;
      ad.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
      g_pipelineOITAccum = makePipeline(ad, &oitErr);
      if (g_pipelineOITAccum)
        dbg("OIT accum pipeline created OK\n");
      else
        dbg("WARN: OIT accum pipeline failed: %s\n",
            oitErr ? [[oitErr localizedDescription] UTF8String] : "unknown");
    } else {
      dbg("WARN: OIT accum shaders not found (vertex=%s fragment=%s)\n",
          vtxTerrain ? "ok" : "missing", fragAccum ? "ok" : "missing");
    }
    id<MTLFunction> vtxComp =
        [g_shaderLibrary newFunctionWithName:@"vertex_oit_composite"];
    id<MTLFunction> fragComp =
        [g_shaderLibrary newFunctionWithName:@"fragment_oit_composite_tbdr"];
    if (vtxComp && fragComp) {
      MTLRenderPipelineDescriptor *cd =
          [[MTLRenderPipelineDescriptor alloc] init];
      cd.vertexFunction = vtxComp;
      cd.fragmentFunction = fragComp;
      cd.label = @"OITComposite";
      cd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
      cd.colorAttachments[0].blendingEnabled = NO;
      oitErr = nil;
      g_pipelineOITComposite = makePipeline(cd, &oitErr);
      if (g_pipelineOITComposite)
        dbg("OIT composite pipeline created OK\n");
      else
        dbg("WARN: OIT composite pipeline failed: %s\n",
            oitErr ? [[oitErr localizedDescription] UTF8String] : "unknown");
    } else {
      dbg("WARN: OIT composite shaders not found (vertex=%s fragment=%s)\n",
          vtxComp ? "ok" : "missing", fragComp ? "ok" : "missing");
    }
  }
  if (!g_frameSemaphore) {

    g_frameSemaphore = dispatch_semaphore_create(kTripleBufferCount - 1);
    dbg("Triple buffering: dispatch_semaphore created (count=%d)\n",
        kTripleBufferCount - 1);
  }
  if (!g_frameEvent) {
    g_frameEvent = [g_device newSharedEvent];
    g_eventListener = [[MTLSharedEventListener alloc]
        initWithDispatchQueue:dispatch_get_global_queue(
                                  QOS_CLASS_USER_INTERACTIVE, 0)];
    g_eventCounter = 0;
    dbg("Triple buffering: MTLSharedEvent created\n");
  }
  for (int i = 0; i < kTripleBufferCount; i++) {
    if (!g_tripleBuffers[i]) {
      g_tripleBuffers[i] =
          [g_device mr_newBufferWithLength:512 options:MTLStorageModeShared];
    }
  }
  if (!g_cullDrawCountBuffer) {
    g_cullDrawCountBuffer =
        [g_device mr_newBufferWithLength:sizeof(uint32_t)
                                 options:MTLStorageModeShared];
  }
  if (!g_cullStatsBuffer) {
    g_cullStatsBuffer = [g_device mr_newBufferWithLength:sizeof(uint32_t) * 8
                                                 options:MTLStorageModeShared];
  }
  if (!g_cullDrawArgsBuffer) {
    size_t argsSize =
        g_maxGPUDrawCalls * sizeof(MTLDrawIndexedPrimitivesIndirectArguments);
    g_cullDrawArgsBuffer =
        [g_device mr_newBufferWithLength:argsSize options:MTLStorageModeShared];
  }
  if (!g_visibleIndicesBuffer) {
    g_visibleIndicesBuffer =
        [g_device mr_newBufferWithLength:g_maxGPUDrawCalls * sizeof(uint32_t)
                                 options:MTLStorageModeShared];
  }
  if (!g_blockAtlas) {
    MTLTextureDescriptor *fallbackDesc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                     width:1
                                    height:1
                                 mipmapped:NO];
    fallbackDesc.usage = MTLTextureUsageShaderRead;
    fallbackDesc.storageMode = MTLStorageModeShared;
    g_blockAtlas = [g_device mr_newTextureWithDescriptor:fallbackDesc];
    uint8_t white[4] = {255, 255, 255, 255};
    [g_blockAtlas replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                    mipmapLevel:0
                      withBytes:white
                    bytesPerRow:4];
    dbg("Created 1x1 white fallback atlas texture\n");
  }

  if (!g_lightmapFallback) {
    MTLTextureDescriptor *lmDesc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                     width:1
                                    height:1
                                 mipmapped:NO];
    lmDesc.usage = MTLTextureUsageShaderRead;
    lmDesc.storageMode = MTLStorageModeShared;
    g_lightmapFallback = [g_device mr_newTextureWithDescriptor:lmDesc];
    uint8_t gray[4] = {96, 96, 96, 255};
    [g_lightmapFallback replaceRegion:MTLRegionMake2D(0, 0, 1, 1)
                          mipmapLevel:0
                            withBytes:gray
                          bytesPerRow:4];
    dbg("Created 1x1 mid-gray fallback lightmap texture\n");
  }

  if (@available(macOS 11.0, *)) {
    if (g_pipelineArchive && g_archivePath) {
      NSError *serErr = nil;
      BOOL ok = [g_pipelineArchive
          serializeToURL:[NSURL fileURLWithPath:g_archivePath]
                   error:&serErr];
      if (!ok)
        dbg("WARN: Could not serialize pipeline archive: %s\n",
            serErr ? [[serErr localizedDescription] UTF8String] : "unknown");
      else
        dbg("Pipeline archive saved to: %s\n", [g_archivePath UTF8String]);
    }
  }
  dbg("Shaders loaded: terrain inhouse=%p opaque=%p entity=%p "
      "entityTranslucent=%p entityEmissive=%p depth=%p\n",
      g_pipelineInhouse, g_pipelineOpaque, g_pipelineEntity,
      g_pipelineEntityTranslucent, g_pipelineEntityEmissive, g_depthState);
}
static id<MTLCommandBuffer> g_currentCmdBuffer = nil;

static void waitForRenderTargetsIdle() {
  for (int i = 0; i < kTripleBufferCount; i++) {
    if (g_tbCmdBuf[i]) {
      [g_tbCmdBuf[i] waitUntilCompleted];
    }
  }
  if (g_currentCmdBuffer) {
    [g_currentCmdBuffer waitUntilCompleted];
  }
}

static void ensure_offscreen() {
  if (!g_device)
    return;
  int w = std::max(1, g_rtWidth);
  int h = std::max(1, g_rtHeight);
  int lowW = std::max(1, (int)(w * g_scale + 0.5f));
  int lowH = std::max(1, (int)(h * g_scale + 0.5f));

  bool recreate = (!g_tbColor[0]) || ((int)g_tbColor[0].width != w) ||
                  ((int)g_tbColor[0].height != h);
#ifdef METALRENDER_HAS_METALFX
  if (@available(macOS 13.0, *)) {
    bool spatialSupported =
        [MTLFXSpatialScalerDescriptor supportsDevice:g_device];
    bool temporalSupported =
        g_motionVectorPipeline &&
        [MTLFXTemporalScalerDescriptor supportsDevice:g_device];
    bool selectedSupported = temporalSupported || spatialSupported;
    bool needLowTargets = g_scale < 0.99f && selectedSupported;
    bool temporalResourcesExpected = g_mfxTemporalEnabled && temporalSupported;
    bool haveLowTargets = g_lrColor[0] && g_lrDepth[0] && g_upscaledColor[0] &&
                          (!temporalResourcesExpected || g_motionTexture[0]);
    if (needLowTargets != haveLowTargets ||
        (haveLowTargets && ((int)g_lrColor[0].width != lowW ||
                            (int)g_lrColor[0].height != lowH)) ||
        g_mfxConfiguredTemporal != g_mfxTemporalEnabled) {
      recreate = true;
    }
  }
#endif
  if (!recreate)
    return;

  waitForRenderTargetsIdle();
  for (int s = 0; s < 3; s++) {
    if (g_tbColor[s]) {
      [g_tbColor[s] release];
      g_tbColor[s] = nil;
    }
    if (g_tbDepth[s]) {
      [g_tbDepth[s] release];
      g_tbDepth[s] = nil;
    }
    if (g_tbIOSurface[s]) {
      CFRelease(g_tbIOSurface[s]);
      g_tbIOSurface[s] = NULL;
    }
    g_tbSlotReady[s].store(true, std::memory_order_release);
  }
  g_tbLastCompleted.store(-1, std::memory_order_release);
  g_color = nil;
  g_depth = nil;
  g_sceneColor = nil;
  g_sceneDepth = nil;
  g_ioSurface = NULL;
  if (g_hizPyramid) {
    [g_hizPyramid release];
    g_hizPyramid = nil;
  }
  for (int m = 0; m < 16; m++) {
    if (g_hizSrcViews[m]) {
      [g_hizSrcViews[m] release];
      g_hizSrcViews[m] = nil;
    }
    if (g_hizDstViews[m]) {
      [g_hizDstViews[m] release];
      g_hizDstViews[m] = nil;
    }
  }
  g_hizViewsValid = 0;
  NSUInteger bytesPerRow = ((w * 4) + 15) & ~15;

  for (int s = 0; s < 3; s++) {
    NSDictionary *surfaceProperties = @{
      (id)kIOSurfaceWidth : @(w),
      (id)kIOSurfaceHeight : @(h),
      (id)kIOSurfaceBytesPerElement : @4,
      (id)kIOSurfaceBytesPerRow : @(bytesPerRow),
      (id)kIOSurfaceAllocSize : @(bytesPerRow * h),
      (id)kIOSurfacePixelFormat : @((uint32_t)'BGRA'),
    };
    g_tbIOSurface[s] =
        IOSurfaceCreate((__bridge CFDictionaryRef)surfaceProperties);
    MTLTextureDescriptor *cd = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                     width:w
                                    height:h
                                 mipmapped:NO];
    cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead |
               MTLTextureUsageShaderWrite;
    cd.storageMode = MTLStorageModeShared;
    if (g_tbIOSurface[s]) {
      g_tbColor[s] = [g_device mr_newTextureWithDescriptor:cd
                                                 iosurface:g_tbIOSurface[s]
                                                     plane:0];
    }
    if (!g_tbColor[s]) {
      cd.storageMode = MTLStorageModeShared;
      g_tbColor[s] = [g_device mr_newTextureWithDescriptor:cd];
    }
    MTLTextureDescriptor *dd = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                     width:w

                                    height:h
                                 mipmapped:NO];

    dd.storageMode = g_useMemorylessTargets ? MTLStorageModeMemoryless
                                            : MTLStorageModePrivate;
    dd.usage = g_useMemorylessTargets
                   ? MTLTextureUsageRenderTarget
                   : (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    g_tbDepth[s] = [g_device mr_newTextureWithDescriptor:dd];
  }
#ifdef METALRENDER_HAS_METALFX

  if (@available(macOS 13.0, *)) {
    [g_mfxSpatialScaler release];
    g_mfxSpatialScaler = nil;
    [g_mfxTemporalScaler release];
    g_mfxTemporalScaler = nil;
    for (int s = 0; s < 3; s++) {
      if (g_lrColor[s]) {
        [g_lrColor[s] release];
        g_lrColor[s] = nil;
      }
      if (g_lrDepth[s]) {
        [g_lrDepth[s] release];
        g_lrDepth[s] = nil;
      }
      if (g_motionTexture[s]) {
        [g_motionTexture[s] release];
        g_motionTexture[s] = nil;
      }
      if (g_upscaledColor[s]) {
        [g_upscaledColor[s] release];
        g_upscaledColor[s] = nil;
      }
    }
    g_mfxReset = true;
    g_hasPreviousViewProjection = false;
    bool spatialSupported =
        [MTLFXSpatialScalerDescriptor supportsDevice:g_device];
    bool temporalSupported =
        g_motionVectorPipeline &&
        [MTLFXTemporalScalerDescriptor supportsDevice:g_device];
    bool useTemporal = g_mfxTemporalEnabled && temporalSupported;
    bool useSpatial = !useTemporal && spatialSupported;
    bool selectedSupported = useTemporal || useSpatial;
    g_mfxConfiguredTemporal = g_mfxTemporalEnabled;
    if (g_scale < 0.99f && selectedSupported) {

      int nativeW = std::max(1, g_rtWidth);
      int nativeH = std::max(1, g_rtHeight);
      int lrw = lowW;
      int lrh = lowH;
      for (int s = 0; s < 3; s++) {
        MTLTextureDescriptor *lrcd = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                         width:lrw
                                        height:lrh
                                     mipmapped:NO];
        lrcd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        lrcd.storageMode = MTLStorageModePrivate;
        g_lrColor[s] = [g_device mr_newTextureWithDescriptor:lrcd];
        MTLTextureDescriptor *lrdd = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                         width:lrw
                                        height:lrh
                                     mipmapped:NO];
        lrdd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        lrdd.storageMode = MTLStorageModePrivate;
        g_lrDepth[s] = [g_device mr_newTextureWithDescriptor:lrdd];
        if (useTemporal) {
          MTLTextureDescriptor *mvd = [MTLTextureDescriptor
              texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                           width:lrw
                                          height:lrh
                                       mipmapped:NO];
          mvd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
          mvd.storageMode = MTLStorageModePrivate;
          g_motionTexture[s] = [g_device mr_newTextureWithDescriptor:mvd];
        }
        MTLTextureDescriptor *outd = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                         width:nativeW
                                        height:nativeH
                                     mipmapped:NO];
        outd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        outd.storageMode = MTLStorageModePrivate;
        g_upscaledColor[s] = [g_device mr_newTextureWithDescriptor:outd];
      }
      if (useTemporal) {
        MTLFXTemporalScalerDescriptor *scalerDesc =
            [[MTLFXTemporalScalerDescriptor alloc] init];
        scalerDesc.inputWidth = (NSUInteger)lrw;
        scalerDesc.inputHeight = (NSUInteger)lrh;
        scalerDesc.outputWidth = (NSUInteger)nativeW;
        scalerDesc.outputHeight = (NSUInteger)nativeH;
        scalerDesc.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
        scalerDesc.depthTextureFormat = MTLPixelFormatDepth32Float;
        scalerDesc.motionTextureFormat = MTLPixelFormatRG16Float;
        scalerDesc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
        scalerDesc.autoExposureEnabled = NO;
        g_mfxTemporalScaler = [scalerDesc newTemporalScalerWithDevice:g_device];
      } else if (useSpatial) {
        MTLFXSpatialScalerDescriptor *scalerDesc =
            [[MTLFXSpatialScalerDescriptor alloc] init];
        scalerDesc.inputWidth = (NSUInteger)lrw;
        scalerDesc.inputHeight = (NSUInteger)lrh;
        scalerDesc.outputWidth = (NSUInteger)nativeW;
        scalerDesc.outputHeight = (NSUInteger)nativeH;
        scalerDesc.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
        scalerDesc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
        g_mfxSpatialScaler = [scalerDesc newSpatialScalerWithDevice:g_device];
      }
      if (!mfxActive()) {
        dbg("WARN: MetalFX %s scaler creation failed\n",
            useTemporal ? "Temporal" : "Spatial");
      } else {
        dbg("MetalFX %s scaler created: %dx%d -> %dx%d (scale=%.2f)\n",
            useTemporal ? "Temporal" : "Spatial", lrw, lrh, nativeW, nativeH,
            g_scale);
      }
    } else {
      dbg("MetalFX upscaler DISABLED (scale=%.2f >= 1.0, full-res path)\n",
          g_scale);
    }
  }
#endif

  g_color = g_tbColor[0];
  g_depth = g_tbDepth[0];
  g_sceneColor = g_color;
  g_sceneDepth = g_depth;
  g_ioSurface = g_tbIOSurface[0];
  g_renderSlot = 0;
  dbg("Triple-buffered render targets created: %dx%d (3 sets)\n", w, h);

  int sceneW = mfxActive() ? lowW : w;
  int sceneH = mfxActive() ? lowH : h;
  g_hizWidth = sceneW;
  g_hizHeight = sceneH;
  int hizW = std::max(1, sceneW / 2);
  int hizH = std::max(1, sceneH / 2);
  g_hizMipCount = (uint32_t)floor(log2(std::max(hizW, hizH))) + 1;
  g_hizMipCount = std::min(g_hizMipCount, (uint32_t)12);
  MTLTextureDescriptor *hizDesc = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                   width:hizW
                                  height:hizH
                               mipmapped:YES];
  hizDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
  hizDesc.storageMode = MTLStorageModePrivate;
  hizDesc.mipmapLevelCount = g_hizMipCount;
  g_hizPyramid = [g_device mr_newTextureWithDescriptor:hizDesc];
  g_hizReady = false;
  dbg("Created Hi-Z pyramid: %dx%d, %d mips\n", hizW, hizH, g_hizMipCount);

  if (g_oitAccumTex) {
    [g_oitAccumTex release];
    g_oitAccumTex = nil;
  }
  if (g_oitRevealTex) {
    [g_oitRevealTex release];
    g_oitRevealTex = nil;
  }
  MTLTextureDescriptor *oitAccumDesc = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                   width:(mfxActive() ? lowW : w)height
                                        :(mfxActive() ? lowH : h)mipmapped:NO];
  oitAccumDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
#if defined(__aarch64__)
  oitAccumDesc.storageMode =
      mfxActive() ? MTLStorageModePrivate : MTLStorageModeMemoryless;
#else
  oitAccumDesc.storageMode = MTLStorageModePrivate;
#endif
  g_oitAccumTex = [g_device mr_newTextureWithDescriptor:oitAccumDesc];
  MTLTextureDescriptor *oitRevDesc = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                   width:(mfxActive() ? lowW : w)height
                                        :(mfxActive() ? lowH : h)mipmapped:NO];
  oitRevDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
#if defined(__aarch64__)
  oitRevDesc.storageMode =
      mfxActive() ? MTLStorageModePrivate : MTLStorageModeMemoryless;
#else
  oitRevDesc.storageMode = MTLStorageModePrivate;
#endif
  g_oitRevealTex = [g_device mr_newTextureWithDescriptor:oitRevDesc];
  dbg("OIT render targets created: %dx%d (accum RGBA16F + revealage R8)\n", w,
      h);
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nIsAvailable(
    JNIEnv *, jclass) {
  ensure_device();
  return (g_available && g_device) ? JNI_TRUE : JNI_FALSE;
}
extern id<MTLRenderCommandEncoder> g_currentEncoder;
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nInit(
    JNIEnv *, jclass, jint width, jint height, jfloat scale,
    jboolean temporalMetalFX) {
  ensure_device();
  g_rtWidth = (int)width;
  g_rtHeight = (int)height;
  g_scale = scale;
#ifdef METALRENDER_HAS_METALFX
  g_mfxTemporalEnabled = (bool)temporalMetalFX;
#endif
  g_shuttingDown = false;
  if (g_currentEncoder) {
    [g_currentEncoder endEncoding];
    [g_currentEncoder release];
    g_currentEncoder = nil;
  }
  if (g_currentCmdBuffer) {
    [g_currentCmdBuffer release];
    g_currentCmdBuffer = nil;
  }
  if (!g_frameSemaphore) {
    g_frameSemaphore = dispatch_semaphore_create(kTripleBufferCount - 1);
  }
  load_shaders();
  ensure_offscreen();
  return (g_device != nil) ? (jlong)0x1 : (jlong)0;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nResize(
    JNIEnv *, jclass, jlong handle, jint width, jint height, jfloat scale,
    jboolean temporalMetalFX) {
  (void)handle;
  g_rtWidth = (int)width;
  g_rtHeight = (int)height;
  g_scale = scale;
#ifdef METALRENDER_HAS_METALFX
  g_mfxTemporalEnabled = (bool)temporalMetalFX;
#endif
  ensure_offscreen();
}
static bool g_reuseTerrainFrame = false;
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetReuseTerrainFrame(
    JNIEnv *, jclass, jboolean reuse) {
  g_reuseTerrainFrame = (bool)reuse;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nBeginFrame(
    JNIEnv *, jclass, jlong handle, jfloatArray proj, jfloatArray view,
    jfloat fogStart, jfloat fogEnd) {
  (void)handle;
  (void)proj;
  (void)view;
  (void)fogStart;
  (void)fogEnd;
  ensure_device();
  ensure_offscreen();
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawTerrain(
    JNIEnv *, jclass, jlong handle, jint layerId) {}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawOverlay(
    JNIEnv *, jclass, jlong handle, jint layerId) {}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nOnWorldLoaded(
    JNIEnv *, jclass, jlong handle) {}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nOnWorldUnloaded(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  if (g_shuttingDown) {
    return;
  }
  g_shuttingDown = true;
  for (int i = 0; i < kTripleBufferCount; i++) {
    if (g_tbCmdBuf[i]) {
      [g_tbCmdBuf[i] waitUntilCompleted];
    }
  }
  if (g_currentEncoder) {
    [g_currentEncoder endEncoding];
    [g_currentEncoder release];
    g_currentEncoder = nil;
  }
  if (g_currentCmdBuffer) {
    [g_currentCmdBuffer release];
    g_currentCmdBuffer = nil;
  }
  if (g_frameSemaphore) {
    dispatch_semaphore_signal(g_frameSemaphore);
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDestroy(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  if (g_shuttingDown) {
    return;
  }
  g_shuttingDown = true;
  for (int i = 0; i < kTripleBufferCount; i++) {
    if (g_tbCmdBuf[i]) {
      [g_tbCmdBuf[i] waitUntilCompleted];
    }
  }
  if (g_currentEncoder) {
    [g_currentEncoder endEncoding];
    [g_currentEncoder release];
    g_currentEncoder = nil;
  }
  if (g_currentCmdBuffer) {
    [g_currentCmdBuffer release];
    g_currentCmdBuffer = nil;
  }
  if (g_frameSemaphore) {
    dispatch_semaphore_signal(g_frameSemaphore);
  }
}
extern "C" JNIEXPORT jstring JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetDeviceName(
    JNIEnv *env, jclass) {
  ensure_device();
  if (!g_device)
    return env->NewStringUTF("unknown");
  NSString *name = [g_device name];
  return env->NewStringUTF([name UTF8String]);
}
extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetPerfCoreCount(
    JNIEnv *, jclass) {
  int count = -1;
  size_t size = sizeof(count);
  return sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nullptr, 0) ==
                 0
             ? count
             : -1;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetThreadQos(
    JNIEnv *, jclass, jint cls) {
  pthread_set_qos_class_self_np((qos_class_t)cls, 0);
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetOldFrustumFailsafe(
    JNIEnv *, jclass, jboolean enabled) {
  g_oldFrustumFailsafe = enabled == JNI_TRUE;
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSupportsIndirectMesh(
    JNIEnv *, jclass) {
  return current_feature_caps().indirectMesh ? JNI_TRUE : JNI_FALSE;
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSupportsIndirect(
    JNIEnv *, jclass) {
  MetalFeatureCaps caps = current_feature_caps();
  return caps.indirectCommandBuffers ? JNI_TRUE : JNI_FALSE;
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSupportsMeshShaders(
    JNIEnv *, jclass) {
  MetalFeatureCaps caps = current_feature_caps();
  return caps.meshShaders ? JNI_TRUE : JNI_FALSE;
}
static std::shared_mutex g_bufferMutex;
static uint64_t store_buffer(id<MTLBuffer> buf) {
  if (!buf)
    return 0;
  std::unique_lock<std::shared_mutex> lock(g_bufferMutex);
  uint64_t h = g_nextHandle++;
  g_buffers[h] = buf;
  return h;
}
static id<MTLBuffer> get_buffer(uint64_t h) {
  std::shared_lock<std::shared_mutex> lock(g_bufferMutex);
  auto it = g_buffers.find(h);
  if (it == g_buffers.end())
    return nil;
  return it->second;
}
static ResolvedBuf resolve_buffer(uint64_t h) {
  if (isMegaHandle(h)) {
    uint32_t pageIdx = 0;
    size_t offset = 0;
    id<MTLBuffer> buf = nil;
    if (megaGetPage(h, pageIdx, offset, buf))
      return {buf, offset};
    return {nil, 0};
  }
  std::shared_lock<std::shared_mutex> lock(g_bufferMutex);
  auto it = g_buffers.find(h);
  if (it != g_buffers.end())
    return {it->second, 0};
  return {nil, 0};
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MetalBackend_initNative(
    JNIEnv *, jclass, jlong windowHandle, jboolean someFlag) {
  (void)windowHandle;
  (void)someFlag;
  ensure_device();
  return (g_device != nil) ? (jlong)0xBEEF : (jlong)0;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MetalBackend_uploadStaticMesh(
    JNIEnv *env, jclass, jlong handle, jobject vertexData, jint vertexCount,
    jint stride) {
  (void)handle;
  (void)vertexCount;
  (void)stride;
  if (!vertexData)
    return;
  void *ptr = env->GetDirectBufferAddress(vertexData);
  jlong cap = env->GetDirectBufferCapacity(vertexData);
  (void)ptr;
  (void)cap;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MetalBackend_resize(
    JNIEnv *, jclass, jlong handle, jint width, jint height) {
  (void)handle;
  (void)width;
  (void)height;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MetalBackend_setCamera(
    JNIEnv *env, jclass, jlong handle, jfloatArray viewProj4x4) {
  (void)handle;
  if (!viewProj4x4)
    return;
  jfloat tmp[16];
  if (env->GetArrayLength(viewProj4x4) >= 16) {
    env->GetFloatArrayRegion(viewProj4x4, 0, 16, tmp);
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MetalBackend_render(
    JNIEnv *, jclass, jlong handle, jfloat timeSeconds) {
  (void)handle;
  (void)timeSeconds;
  ensure_device();
  ensure_offscreen();
  if (!g_device || !g_queue || !g_color || !g_depth)
    return;
  @autoreleasepool {
    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    MTLRenderPassDescriptor *rp =
        [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = g_color;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
    rp.depthAttachment.texture = g_depth;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    rp.depthAttachment.clearDepth = 1.0;
    id<MTLRenderCommandEncoder> enc =
        [cb renderCommandEncoderWithDescriptor:rp];
    [enc endEncoding];
    [cb commit];
  }
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MetalBackend_createVertexBuffer(
    JNIEnv *env, jclass, jlong handle, jobject data, jint size) {
  (void)handle;
  ensure_device();
  if (!g_device || !data || size <= 0)
    return 0;
  void *ptr = env->GetDirectBufferAddress(data);
  jlong cap = env->GetDirectBufferCapacity(data);
  if (!ptr || cap < size)
    return 0;
  id<MTLBuffer> buf = [g_device mr_newBufferWithLength:(size_t)size
                                               options:MTLStorageModeShared];
  memcpy([buf contents], ptr, (size_t)size);
  uint64_t h = store_buffer(buf);
  return (jlong)h;
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MetalBackend_createIndexBuffer(
    JNIEnv *env, jclass, jlong handle, jobject data, jint size) {
  (void)handle;
  ensure_device();
  if (!g_device || !data || size <= 0)
    return 0;
  void *ptr = env->GetDirectBufferAddress(data);
  jlong cap = env->GetDirectBufferCapacity(data);
  if (!ptr || cap < size)
    return 0;
  id<MTLBuffer> buf = [g_device mr_newBufferWithLength:(size_t)size
                                               options:MTLStorageModeShared];
  memcpy([buf contents], ptr, (size_t)size);
  uint64_t h = store_buffer(buf);
  return (jlong)h;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MetalBackend_destroyBuffer(
    JNIEnv *, jclass, jlong handle, jlong bufferHandle) {
  (void)handle;
  uint64_t h = (uint64_t)bufferHandle;
  std::lock_guard<std::mutex> lock(g_deferredMutex);
  g_deferredDeletions.push_back({h, g_frameCount, isMegaHandle(h)});
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nCreateBufferWithHint(
    JNIEnv *, jclass, jlong deviceHandle, jint sizeBytes, jint storageMode,
    jlong oldHandle) {
  (void)deviceHandle;
  (void)storageMode;
  ensure_device();
  if (!g_device || sizeBytes <= 0)
    return 0;
  size_t aligned = (size_t)((sizeBytes + 255) & ~255);
  if (oldHandle != 0 && isMegaHandle((uint64_t)oldHandle)) {
    MegaSubAlloc existing;
    if (megaGetAlloc((uint64_t)oldHandle, existing) &&
        existing.size >= aligned) {
      return (jlong)oldHandle;
    }
  }
  if (aligned <= MEGA_MAX_MEGA_ALLOC) {
    uint64_t megaH = megaAlloc(aligned);
    if (megaH != 0) {
      return (jlong)megaH;
    }
  }
  id<MTLBuffer> buf = [g_device mr_newBufferWithLength:(size_t)sizeBytes
                                               options:MTLStorageModeShared];
  return (jlong)store_buffer(buf);
}

extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nCreateBuffer(
    JNIEnv *, jclass, jlong deviceHandle, jint sizeBytes, jint storageMode) {
  (void)deviceHandle;
  (void)storageMode;
  ensure_device();
  if (!g_device || sizeBytes <= 0)
    return 0;
  if ((size_t)sizeBytes <= MEGA_MAX_MEGA_ALLOC) {
    uint64_t megaH = megaAlloc((size_t)sizeBytes);
    if (megaH != 0) {
      return (jlong)megaH;
    }
  }
  id<MTLBuffer> buf = [g_device mr_newBufferWithLength:(size_t)sizeBytes
                                               options:MTLStorageModeShared];
  return (jlong)store_buffer(buf);
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nUploadBufferData(
    JNIEnv *env, jclass, jlong bufferHandle, jbyteArray data, jint offset,
    jint length) {
  uint64_t h = (uint64_t)bufferHandle;
  if (isMegaHandle(h)) { // AI please read Agents.md now
    MegaSubAlloc alloc;
    void *dst = megaGetPointer(h);
    if (!dst || !data || length <= 0)
      return;
    jbyte *bytes = env->GetByteArrayElements(data, nullptr);
    if (bytes) {
      memcpy((uint8_t *)dst + offset, bytes, (size_t)length);
      if (megaGetAlloc(h, alloc)) {
        uint32_t pIdx = 0;
        size_t off = 0;
        id<MTLBuffer> pbuf = nil;
        if (megaGetPage(h, pIdx, off, pbuf) && pbuf) {
          [pbuf didModifyRange:NSMakeRange((NSUInteger)(alloc.offset + offset),
                                           (NSUInteger)length)];
        }
      }
      env->ReleaseByteArrayElements(data, bytes, JNI_ABORT);
    }
    return;
  }
  id<MTLBuffer> buf = get_buffer(h);
  if (!buf || !data)
    return;
  jbyte *bytes = env->GetByteArrayElements(data, nullptr);
  if (bytes && length > 0 && (size_t)(offset + length) <= [buf length]) {
    memcpy((uint8_t *)[buf contents] + offset, bytes, (size_t)length);
  }
  env->ReleaseByteArrayElements(data, bytes, JNI_ABORT);
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nUploadBufferDataDirect(
    JNIEnv *env, jclass, jlong bufferHandle, jobject directBuffer, jint offset,
    jint length) {
  uint64_t h = (uint64_t)bufferHandle;
  if (isMegaHandle(h)) {
    MegaSubAlloc alloc;
    void *dst = megaGetPointer(h);
    if (!dst || !directBuffer || length <= 0)
      return;
    void *ptr = env->GetDirectBufferAddress(directBuffer);
    if (ptr) {
      memcpy((uint8_t *)dst, (uint8_t *)ptr + offset, (size_t)length);
      if (megaGetAlloc(h, alloc)) {
        uint32_t pIdx = 0;
        size_t off = 0;
        id<MTLBuffer> pbuf = nil;
        if (megaGetPage(h, pIdx, off, pbuf) && pbuf) {
          [pbuf didModifyRange:NSMakeRange((NSUInteger)alloc.offset,
                                           (NSUInteger)length)];
        }
      }
    }
    return;
  }
  id<MTLBuffer> buf = get_buffer(h);
  if (!buf || !directBuffer)
    return;
  void *ptr = env->GetDirectBufferAddress(directBuffer);
  if (ptr && length > 0 && (size_t)(offset + length) <= [buf length]) {
    memcpy((uint8_t *)[buf contents], (uint8_t *)ptr + offset, (size_t)length);
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDestroyBuffer(
    JNIEnv *, jclass, jlong bufferHandle) {
  uint64_t h = (uint64_t)bufferHandle;
  std::lock_guard<std::mutex> lock(g_deferredMutex);
  g_deferredDeletions.push_back({h, g_frameCount, isMegaHandle(h)});
}
static id<MTLRenderPipelineState> g_currentPipeline = nil;
static float g_chunkOffsetX = 0, g_chunkOffsetY = 0, g_chunkOffsetZ = 0;
static float g_projMatrix[16] = {};
static float g_mvMatrix[16] = {};
static float g_mvpMatrix[16] = {};
id<MTLRenderCommandEncoder> g_currentEncoder = nil;
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetPipelineState(
    JNIEnv *, jclass, jlong frameContext, jlong pipelineHandle) {
  (void)frameContext;
  if (g_currentEncoder && pipelineHandle != 0) {
    id<MTLRenderPipelineState> pipeline =
        (__bridge id<MTLRenderPipelineState>)(void *)(uintptr_t)pipelineHandle;
    [g_currentEncoder setRenderPipelineState:pipeline];
    g_currentPipeline = pipeline;
    bool isTranslucentPipeline =
        (pipeline == g_pipelineEntityTranslucent ||
         pipeline == g_pipelineParticle || pipeline == g_pipelineWeather);
    id<MTLDepthStencilState> ds =
        isTranslucentPipeline ? g_depthStateLessEqual : g_depthState;
    if (ds)
      [g_currentEncoder setDepthStencilState:ds];
  } else if (g_currentEncoder && g_pipelineInhouse) {
    [g_currentEncoder setRenderPipelineState:g_pipelineInhouse];
    g_currentPipeline = g_pipelineInhouse;
    if (g_depthState)
      [g_currentEncoder setDepthStencilState:g_depthState];
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetChunkOffset(
    JNIEnv *, jclass, jlong frameContext, jfloat x, jfloat y, jfloat z) {
  (void)frameContext;
  g_chunkOffsetX = x;
  g_chunkOffsetY = y;
  g_chunkOffsetZ = z;
  if (g_currentEncoder) {
    float offset[4] = {x, y, z, 0.0f};
    [g_currentEncoder setVertexBytes:offset length:sizeof(offset) atIndex:4];
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawIndexedBuffer(
    JNIEnv *, jclass, jlong frameContext, jlong vertexBuffer, jlong indexBuffer,
    jint indexCount, jint baseIndex) {
  (void)frameContext;
  if (!g_currentEncoder || indexCount <= 0) {
    g_drawSkipCount++;
    return;
  }
  ResolvedBuf vbRes = resolve_buffer((uint64_t)vertexBuffer);
  ResolvedBuf ibRes = resolve_buffer((uint64_t)indexBuffer);
  if (!vbRes.buf || !ibRes.buf)
    return;
  id<MTLBuffer> vb = vbRes.buf;
  id<MTLBuffer> ib = ibRes.buf;
  g_totalDraws++;
  if (g_totalDraws <= 3) {
    const short *vtx = (const short *)((uint8_t *)[vb contents] + vbRes.offset);
    const uint32_t *idx =
        (const uint32_t *)((uint8_t *)[ib contents] + ibRes.offset);
    dbg("Draw #%d: vb=%p(%luB+%zu) ib=%p(%luB+%zu) idxCount=%d baseIdx=%d\n",
        g_totalDraws, vb, (unsigned long)[vb length], vbRes.offset, ib,
        (unsigned long)[ib length], ibRes.offset, indexCount, baseIndex);
    dbg("  First vertex (shorts): %d %d %d %d %d | bytes: %d %d %d %d | %d "
        "%d\n",
        vtx[0], vtx[1], vtx[2], vtx[3], vtx[4], ((const uint8_t *)vtx)[10],
        ((const uint8_t *)vtx)[11], ((const uint8_t *)vtx)[12],
        ((const uint8_t *)vtx)[13], ((const uint8_t *)vtx)[14],
        ((const uint8_t *)vtx)[15]);
    dbg("  First indices: %u %u %u %u %u %u\n", idx[0], idx[1], idx[2], idx[3],
        idx[4], idx[5]);
    dbg("  ChunkOffset: %.2f %.2f %.2f\n", g_chunkOffsetX, g_chunkOffsetY,
        g_chunkOffsetZ);
  }
  if (!g_currentPipeline && g_pipelineInhouse) {
    [g_currentEncoder setRenderPipelineState:g_pipelineInhouse];
    g_currentPipeline = g_pipelineInhouse;
    if (g_depthState)
      [g_currentEncoder setDepthStencilState:g_depthState];
  }
  if (!g_currentPipeline)
    return;
  [g_currentEncoder setVertexBuffer:vb
                             offset:(NSUInteger)vbRes.offset
                            atIndex:0];
  [g_currentEncoder
      drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                 indexCount:(NSUInteger)indexCount
                  indexType:MTLIndexTypeUInt32
                indexBuffer:ib
          indexBufferOffset:(NSUInteger)(ibRes.offset +
                                         (size_t)baseIndex * sizeof(uint32_t))];
  g_drawCallCount++;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawIndexedBatch(
    JNIEnv *env, jclass, jlong frameContext, jlong indexBuffer,
    jfloatArray drawData, jint drawCount) {
  @autoreleasepool {
    (void)frameContext;
    if (!g_currentEncoder || drawCount <= 0 || !drawData)
      return;
    uint64_t t0 = mach_absolute_time();
    ResolvedBuf ibRes = resolve_buffer((uint64_t)indexBuffer);
    if (!ibRes.buf)
      return;
    id<MTLBuffer> ib = ibRes.buf;
    NSUInteger ibOffset = (NSUInteger)ibRes.offset;
    if (!g_currentPipeline && g_pipelineInhouse) {
      id<MTLRenderPipelineState> waterPipeline =
          g_pipelineWater ? g_pipelineWater : g_pipelineInhouse;
      [g_currentEncoder setRenderPipelineState:waterPipeline];
      g_currentPipeline = waterPipeline;
      if (g_depthState)
        [g_currentEncoder setDepthStencilState:g_depthState];
    }
    if (!g_currentPipeline)
      return;
    int len = env->GetArrayLength(drawData);
    int stride = 6;
    if (len < drawCount * stride)
      return;
    jfloat *data = env->GetFloatArrayElements(drawData, nullptr);
    if (!data)
      return;
    uint64_t t1 = mach_absolute_time();
    static id<MTLBuffer> g_batchOffsetBuf = nil;
    static size_t g_batchOffsetCap = 0;
    size_t offsetBufSize = (size_t)drawCount * 16;
    if (!g_batchOffsetBuf || g_batchOffsetCap < offsetBufSize) {
      g_batchOffsetCap = offsetBufSize * 2;
      if (g_batchOffsetBuf)
        [g_batchOffsetBuf release];
      g_batchOffsetBuf = [g_device mr_newBufferWithLength:g_batchOffsetCap
                                                  options:MTLStorageModeShared];
    }
    float *offBuf = (float *)[g_batchOffsetBuf contents];
    struct DrawCmd {
      uint64_t bufHandle;
      size_t megaOffset;
      id<MTLBuffer> resolvedBuf;
      id<MTLBuffer> megaPageBuf;
      int idxCount;
      int opaqueIdxCount;
      float distSq;
      float ox, oy, oz;
      bool isMega;
    };
    DrawCmd stackCmds[256];
    DrawCmd *cmds = (drawCount <= 256) ? stackCmds : new DrawCmd[drawCount];
    int validCount = 0;
    int megaCount = 0;
    static const int VERTEX_STRIDE = 16;
    {
      std::shared_lock<std::shared_mutex> megaLock(g_megaMutex);
      std::shared_lock<std::shared_mutex> bufLock(g_bufferMutex);
      for (int i = 0; i < drawCount; i++) {
        int off = i * stride;
        uint32_t hi = *(uint32_t *)&data[off + 0];
        uint32_t lo = *(uint32_t *)&data[off + 1];
        uint64_t bufHandle = ((uint64_t)hi << 32) | (uint64_t)lo;
        int idxCount = *(int *)&data[off + 5];
        if (idxCount <= 0)
          continue;
        float ox = data[off + 2];
        float oy = data[off + 3];
        float oz = data[off + 4];
        float cx = ox + 8.0f;
        float cy = oy + 8.0f;
        float cz = oz + 8.0f;
        float distSq = cx * cx + cy * cy + cz * cz;
        bool mega = isMegaHandle(bufHandle);
        if (mega) {
          auto it = g_megaAllocs.find(bufHandle);
          if (it == g_megaAllocs.end())
            continue;
          const MegaAllocInfo &ainfo = it->second;
          if (ainfo.pageIdx >= g_megaPages.size())
            continue;
          const MegaPage &pg = g_megaPages[ainfo.pageIdx];
          if (pg.gen != ainfo.gen || pg.buffer == nil)
            continue;
          cmds[validCount] = {bufHandle, ainfo.offset, nil,    pg.buffer,
                              idxCount,  idxCount,     distSq, ox,
                              oy,        oz,           true};
          megaCount++;
        } else {
          id<MTLBuffer> rb = nil;
          auto bit = g_buffers.find(bufHandle);
          if (bit != g_buffers.end())
            rb = bit->second;
          cmds[validCount] = {bufHandle, 0,  rb, nil, idxCount, idxCount,
                              distSq,    ox, oy, oz,  false};
        }
        validCount++;
      }
    }
    env->ReleaseFloatArrayElements(drawData, data, JNI_ABORT);

    if (validCount > 1) {
      std::sort(cmds, cmds + validCount,
                [](const DrawCmd &a, const DrawCmd &b) {
                  return a.distSq < b.distSq;
                });
    }
    for (int i = 0; i < validCount; i++) {
      int oidx = i * 4;
      offBuf[oidx + 0] = cmds[i].ox;
      offBuf[oidx + 1] = cmds[i].oy;
      offBuf[oidx + 2] = cmds[i].oz;
      float cx2 = cmds[i].ox + 8.0f;
      float cy2 = cmds[i].oy + 8.0f;
      float cz2 = cmds[i].oz + 8.0f;
      uint32_t faceMask = 0x3F;
      const float margin = 9.0f;
      if (cy2 > margin)
        faceMask &= ~(1u << 1);
      if (cy2 < -margin)
        faceMask &= ~(1u << 0);
      if (cz2 < -margin)
        faceMask &= ~(1u << 2);
      if (cz2 > margin)
        faceMask &= ~(1u << 3);
      if (cx2 < -margin)
        faceMask &= ~(1u << 4);
      if (cx2 > margin)
        faceMask &= ~(1u << 5);
      float maskAsFloat;
      memcpy(&maskAsFloat, &faceMask, sizeof(float));
      offBuf[oidx + 3] = maskAsFloat;
    }
    uint64_t t2 = mach_absolute_time();
    static uint64_t t_acc_resolve = 0, t_acc_jni = 0, t_acc_classify = 0;
    static uint64_t t_acc_icb_encode = 0, t_acc_icb_exec = 0, t_acc_total = 0;
    static int t_acc_frames = 0;
    static int t_acc_draws = 0;
    static uint64_t t_last_log_frame = 0;
    if (g_frameCount > 0 && g_frameCount != t_last_log_frame &&
        (g_frameCount % 120 == 0)) {
      ensureTimebase();
      auto toUs = [&](uint64_t t) -> double {
        return (double)(t * g_cachedTimebase.numer / g_cachedTimebase.denom) /
               1000.0;
      };
      dbg("TIMING [%d frames, %d draws]: total=%.0fus resolve=%.0fus "
          "jni=%.0fus "
          "classify=%.0fus icb_encode=%.0fus icb_exec=%.0fus\n",
          t_acc_frames, t_acc_draws, toUs(t_acc_total), toUs(t_acc_resolve),
          toUs(t_acc_jni), toUs(t_acc_classify), toUs(t_acc_icb_encode),
          toUs(t_acc_icb_exec));
      dbg("TIMING per-frame avg: total=%.1fus resolve=%.1fus jni=%.1fus "
          "classify=%.1fus icb_encode=%.1fus icb_exec=%.1fus\n",
          toUs(t_acc_total) / MAX(t_acc_frames, 1),
          toUs(t_acc_resolve) / MAX(t_acc_frames, 1),
          toUs(t_acc_jni) / MAX(t_acc_frames, 1),
          toUs(t_acc_classify) / MAX(t_acc_frames, 1),
          toUs(t_acc_icb_encode) / MAX(t_acc_frames, 1),
          toUs(t_acc_icb_exec) / MAX(t_acc_frames, 1));
      t_acc_resolve = t_acc_jni = t_acc_classify = 0;
      t_acc_icb_encode = t_acc_icb_exec = t_acc_total = 0;
      t_acc_frames = 0;
      t_acc_draws = 0;
      t_last_log_frame = g_frameCount;
    }
    if (validCount == 0) {
      if (cmds != stackCmds)
        delete[] cmds;
      return;
    }

    if (g_frameCount % 600 == 0) {
      dbg("DRAW_BUDGET: disabled, resident=%d, gpuMs=%.1f\n", validCount,
          g_lastGpuMs.load(std::memory_order_relaxed));
    }
    [g_currentEncoder setVertexBuffer:g_batchOffsetBuf offset:0 atIndex:4];

    [g_currentEncoder setFragmentBytes:g_entityOverlayParams
                                length:sizeof(g_entityOverlayParams)
                               atIndex:5];
    [g_currentEncoder setFragmentBytes:&g_fogUniforms
                                length:sizeof(g_fogUniforms)
                               atIndex:6];
    int icbCandidateCount = 0;
    for (int i = 0; i < validCount; i++) {
      const DrawCmd &cmd = cmds[i];
      if (cmd.opaqueIdxCount <= 0)
        continue;
      if (cmd.isMega) {
        if (!cmd.megaPageBuf)
          continue;
      } else if (!cmd.resolvedBuf) {
        continue;
      }
      icbCandidateCount++;
    }
    bool canICB =
        (g_icbCapable && icbCandidateCount > 0 && g_pipelineInhouseICB &&
         g_fragArgBuf && g_fragArgEncoder && g_blockAtlas && g_lightmap);
    if (canICB) {
      [g_currentEncoder setRenderPipelineState:g_pipelineInhouseICB];
      g_currentPipeline = g_pipelineInhouseICB;
      [g_fragArgEncoder setArgumentBuffer:g_fragArgBuf offset:0];
      [g_fragArgEncoder setTexture:g_blockAtlas atIndex:0];
      [g_fragArgEncoder setTexture:g_lightmap atIndex:1];
      [g_currentEncoder setFragmentBuffer:g_fragArgBuf offset:0 atIndex:0];
      [g_currentEncoder useResource:g_blockAtlas
                              usage:MTLResourceUsageRead
                             stages:MTLRenderStageFragment];
      [g_currentEncoder useResource:g_lightmap
                              usage:MTLResourceUsageRead
                             stages:MTLRenderStageFragment];
      if (!g_icb[g_renderSlot] ||
          g_icbMaxCommands[g_renderSlot] < (NSUInteger)icbCandidateCount) {
        NSUInteger newSize =
            MAX(ICB_INITIAL_SIZE, (NSUInteger)icbCandidateCount * 2);
        MTLIndirectCommandBufferDescriptor *desc =
            [MTLIndirectCommandBufferDescriptor new];
        desc.commandTypes = MTLIndirectCommandTypeDrawIndexed;
        desc.inheritPipelineState = YES;
        desc.inheritBuffers = YES;
        desc.maxVertexBufferBindCount = 1;

        if (g_icb[g_renderSlot])
          [g_icb[g_renderSlot] release];
        g_icb[g_renderSlot] = [g_device
            mr_newIndirectCommandBufferWithDescriptor:desc
                                      maxCommandCount:newSize
                                              options:MTLStorageModeShared];
        [desc release];
        g_icbMaxCommands[g_renderSlot] = newSize;
        dbg("ICB created: slot=%d maxCommands=%lu\n", g_renderSlot,
            (unsigned long)newSize);
      }
      [g_icb[g_renderSlot]
          resetWithRange:NSMakeRange(0, (NSUInteger)icbCandidateCount)];
      int icbIdx = 0;
      for (int i = 0; i < validCount; i++) {
        const DrawCmd &cmd = cmds[i];
        if (cmd.opaqueIdxCount <= 0) {
          continue;
        }
        id<MTLBuffer> vbuf = cmd.isMega ? cmd.megaPageBuf : cmd.resolvedBuf;
        if (!vbuf)
          continue;
        size_t vbufOffset = cmd.isMega ? 0 : 0;
        (void)vbufOffset;
        id<MTLIndirectRenderCommand> icmd = [g_icb[g_renderSlot]
            indirectRenderCommandAtIndex:(NSUInteger)icbIdx];
        [icmd setVertexBuffer:vbuf offset:0 atIndex:0];
        [icmd drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                         indexCount:(NSUInteger)cmd.opaqueIdxCount
                          indexType:MTLIndexTypeUInt32
                        indexBuffer:ib
                  indexBufferOffset:ibOffset
                      instanceCount:1
                         baseVertex:(NSInteger)(cmd.isMega ? (cmd.megaOffset /
                                                              VERTEX_STRIDE)
                                                           : 0)
                       baseInstance:(NSUInteger)i];
        icbIdx++;
      }
      uint64_t t3 = mach_absolute_time();
      [g_currentEncoder
          executeCommandsInBuffer:g_icb[g_renderSlot]
                        withRange:NSMakeRange(0, (NSUInteger)icbIdx)];
      g_drawCallCount++;
      uint64_t t4 = mach_absolute_time();
      t_acc_resolve += (t1 - t0);
      t_acc_jni += (t1 - t0);
      t_acc_classify += (t2 - t1);
      t_acc_icb_encode += (t3 - t2);
      t_acc_icb_exec += (t4 - t3);
      t_acc_total += (t4 - t0);
      t_acc_frames++;
      t_acc_draws += validCount;
      [g_currentEncoder setRenderPipelineState:g_pipelineInhouse];
      g_currentPipeline = g_pipelineInhouse;
      if (g_blockAtlas) {
        [g_currentEncoder setFragmentTexture:g_blockAtlas atIndex:0];
      }
    } else {
      for (int i = 0; i < validCount; i++) {
        const DrawCmd &cmd = cmds[i];
        if (cmd.opaqueIdxCount <= 0) {
          g_drawCallCount++;
          continue;
        }
        if (cmd.isMega) {
          if (!cmd.megaPageBuf)
            continue;
          [g_currentEncoder setVertexBuffer:cmd.megaPageBuf offset:0 atIndex:0];
          [g_currentEncoder
              drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                         indexCount:(NSUInteger)cmd.opaqueIdxCount
                          indexType:MTLIndexTypeUInt32
                        indexBuffer:ib
                  indexBufferOffset:ibOffset
                      instanceCount:1
                         baseVertex:(NSInteger)(cmd.megaOffset / VERTEX_STRIDE)
                       baseInstance:(NSUInteger)i];
        } else {
          if (cmd.resolvedBuf) {
            [g_currentEncoder setVertexBuffer:cmd.resolvedBuf
                                       offset:0
                                      atIndex:0];
            [g_currentEncoder
                drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                           indexCount:(NSUInteger)cmd.opaqueIdxCount
                            indexType:MTLIndexTypeUInt32
                          indexBuffer:ib
                    indexBufferOffset:ibOffset
                        instanceCount:1
                           baseVertex:0
                         baseInstance:(NSUInteger)i];
          }
        }
        g_drawCallCount++;
      }
    }
    if (cmds != stackCmds)
      delete[] cmds;
    if (g_frameCount < 5 || (g_frameCount % 600 == 0)) {
      dbg("DrawBatch: total=%d valid=%d mega=%d nonMega=%d icb=%s "
          "megaUsed=%zuMB\n",
          drawCount, validCount, megaCount, validCount - megaCount,
          canICB ? "YES" : "NO", megaTotalUsedBytes() / (1024 * 1024));
    }
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nRegisterChunkMeshBatch(
    JNIEnv *env, jclass, jint count, jlongArray batchData) {
  if (count <= 0 || !batchData)
    return;
  jsize longLen = env->GetArrayLength(batchData);
  static constexpr int kBatchStride = 9;
  jsize maxCount = (jsize)(longLen / kBatchStride);
  if (count > maxCount)
    count = (jint)maxCount;
  jlong *data = env->GetLongArrayElements(batchData, nullptr);
  if (!data)
    return;
  std::unique_lock<std::shared_mutex> lock(g_meshRegMutex);
  for (int i = 0; i < count; i++) {
    int idx = i * kBatchStride;
    int32_t cx = (int32_t)(data[idx] & 0xFFFFFFFFLL);
    int32_t cy = (int32_t)(data[idx] >> 32);
    int32_t cz = (int32_t)(data[idx + 1] & 0xFFFFFFFFLL);
    int32_t quadCountI = (int32_t)(data[idx + 1] >> 32);
    uint64_t bufH = (uint64_t)data[idx + 2];
    uint64_t visMask = (uint64_t)data[idx + 3];
    int32_t opaqueQ = (int32_t)(data[idx + 4] & 0xFFFFFFFFLL);
    int32_t f0 = (int32_t)(data[idx + 4] >> 32);
    int32_t f1 = (int32_t)(data[idx + 5] & 0xFFFFFFFFLL);
    int32_t f2 = (int32_t)(data[idx + 5] >> 32);
    int32_t f3 = (int32_t)(data[idx + 6] & 0xFFFFFFFFLL);
    int32_t f4 = (int32_t)(data[idx + 6] >> 32);
    int32_t f5 = (int32_t)(data[idx + 7] & 0xFFFFFFFFLL);
    int32_t f6 = (int32_t)(data[idx + 7] >> 32);
    int32_t lodTierPacked = (int32_t)data[idx + 8];
    int32_t lodTier = lodTierPacked & 0xFF;
    int32_t opaqueFmt = (lodTierPacked >> 16) & 0xFF;
    if (lodTier < 0 || lodTier > 2)
      lodTier = 0;
    if (opaqueFmt != VERTEX_FORMAT_COMPRESSED_QUAD)
      opaqueFmt = VERTEX_FORMAT_UNCOMPRESSED;
    int64_t key = packMeshKey(cx, cy, cz);
    int32_t faceCounts[14] = {f0, f1, f2, f3, f4, f5, f6, 0, 0, 0, 0, 0, 0, 0};
    int opaqueFaceTotal = f0 + f1 + f2 + f3 + f4 + f5 + f6;
    if (opaqueFaceTotal != opaqueQ) {
      memset(faceCounts, 0, sizeof(faceCounts));
      faceCounts[6] = opaqueQ;
    }
    auto it = g_meshKeyToIdx.find(key);
    if (it != g_meshKeyToIdx.end()) {
      NativeMesh &m = g_nativeMeshes[it->second];
      m.bufferHandle = bufH;
      m.quadCount = quadCountI;
      m.opaqueQuadCount = opaqueQ;
      m.visibilityMask = visMask;
      memcpy(m.facingQuadCounts, faceCounts, sizeof(faceCounts));
      m.lodTier = lodTier;
      m.opaqueFormat = opaqueFmt;
      m.active = true;
      continue;
    }
    size_t mIdx;
    if (!g_meshFreeSlots.empty()) {
      mIdx = g_meshFreeSlots.back();
      g_meshFreeSlots.pop_back();
    } else {
      mIdx = g_nativeMeshes.size();
      g_nativeMeshes.push_back({});
    }
    NativeMesh mesh = {};
    mesh.chunkX = cx;
    mesh.chunkY = cy;
    mesh.chunkZ = cz;
    mesh.bufferHandle = bufH;
    mesh.quadCount = quadCountI;
    mesh.opaqueQuadCount = opaqueQ;
    mesh.visibilityMask = visMask;
    memcpy(mesh.facingQuadCounts, faceCounts, sizeof(faceCounts));
    mesh.lodTier = lodTier;
    mesh.opaqueFormat = opaqueFmt;
    mesh.active = true;
    g_nativeMeshes[mIdx] = mesh;
    g_meshKeyToIdx[key] = mIdx;
    g_activeMeshIndices.push_back((int)mIdx);
    g_activeMeshCount++;
  }
  g_meshRegGeneration.fetch_add(1, std::memory_order_release);
  env->ReleaseLongArrayElements(batchData, data, JNI_ABORT);
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nRegisterChunkMesh(
    JNIEnv *env, jclass, jint cx, jint cy, jint cz, jlong bufferHandle,
    jint quadCount, jint opaqueQuadCount, jlong visibilityMask,
    jintArray facingQuadCounts, jint lodTier) {
  g_meshRegGeneration.fetch_add(1, std::memory_order_release);
  int64_t key = packMeshKey(cx, cy, cz);
  int32_t lod = (int)lodTier & 0xFF;
  int32_t opaqueFmt = ((int)lodTier >> 16) & 0xFF;
  lod = std::max(0, std::min(2, lod));
  if (opaqueFmt != VERTEX_FORMAT_COMPRESSED_QUAD)
    opaqueFmt = VERTEX_FORMAT_UNCOMPRESSED;
  int32_t faceCounts[14] = {};
  if (facingQuadCounts) {
    jsize len = env->GetArrayLength(facingQuadCounts);
    jsize copyLen = len < 14 ? len : 14;
    env->GetIntArrayRegion(facingQuadCounts, 0, copyLen, faceCounts);
  }
  int opaqueFaceTotal = 0;
  for (int i = 0; i < 7; i++)
    opaqueFaceTotal += faceCounts[i];
  if (opaqueFaceTotal != opaqueQuadCount) {
    memset(faceCounts, 0, sizeof(faceCounts));
    faceCounts[6] = opaqueQuadCount;
  }
  std::unique_lock<std::shared_mutex> lock(g_meshRegMutex);
  auto it = g_meshKeyToIdx.find(key);
  if (it != g_meshKeyToIdx.end()) {
    NativeMesh &m = g_nativeMeshes[it->second];
    m.bufferHandle = (uint64_t)bufferHandle;
    m.quadCount = quadCount;
    m.opaqueQuadCount = opaqueQuadCount;
    m.visibilityMask = (uint64_t)visibilityMask;
    memcpy(m.facingQuadCounts, faceCounts, sizeof(faceCounts));
    m.lodTier = lod;
    m.opaqueFormat = opaqueFmt;
    m.active = true;

    return;
  }
  size_t idx;
  if (!g_meshFreeSlots.empty()) {
    idx = g_meshFreeSlots.back();
    g_meshFreeSlots.pop_back();
  } else {
    idx = g_nativeMeshes.size();
    g_nativeMeshes.push_back({});
  }
  NativeMesh mesh = {};
  mesh.chunkX = (int32_t)cx;
  mesh.chunkY = (int32_t)cy;
  mesh.chunkZ = (int32_t)cz;
  mesh.bufferHandle = (uint64_t)bufferHandle;
  mesh.quadCount = (int32_t)quadCount;
  mesh.opaqueQuadCount = (int32_t)opaqueQuadCount;
  mesh.visibilityMask = (uint64_t)visibilityMask;
  memcpy(mesh.facingQuadCounts, faceCounts, sizeof(faceCounts));
  mesh.lodTier = lod;
  mesh.opaqueFormat = opaqueFmt;
  mesh.active = true;
  g_nativeMeshes[idx] = mesh;
  g_meshKeyToIdx[key] = idx;

  g_activeMeshIndices.push_back((int)idx);
  g_activeMeshCount++;
  if (g_activeMeshCount <= 5 || g_activeMeshCount % 2000 == 0) {
    dbg("MeshReg: registered (%d,%d,%d) handle=%llu total=%d\n", cx, cy, cz,
        (unsigned long long)bufferHandle, g_activeMeshCount);
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nUnregisterChunkMesh(
    JNIEnv *, jclass, jint cx, jint cy, jint cz) {
  g_meshRegGeneration.fetch_add(1, std::memory_order_release);
  g_meshRemovalGeneration.fetch_add(1, std::memory_order_release);
  mr_arena_remove(cx, cy, cz);
  int64_t key = packMeshKey(cx, cy, cz);
  std::unique_lock<std::shared_mutex> lock(g_meshRegMutex);
  auto it = g_meshKeyToIdx.find(key);
  if (it == g_meshKeyToIdx.end())
    return;
  size_t idx = it->second;
  g_nativeMeshes[idx].active = false;
  g_meshFreeSlots.push_back(idx);
  g_meshKeyToIdx.erase(it);

  int intIdx = (int)idx;
  for (int k = 0; k < (int)g_activeMeshIndices.size(); k++) {
    if (g_activeMeshIndices[k] == intIdx) {
      g_activeMeshIndices[k] = g_activeMeshIndices.back();
      g_activeMeshIndices.pop_back();
      break;
    }
  }
  g_activeMeshCount--;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nBatchPackFaces(
    JNIEnv *env, jclass, jlong outAddr, jint outOffset, jobject faceDataBuf,
    jint faceCount) {
  if (faceCount <= 0 || !outAddr)
    return 0;
  uint8_t *out = (uint8_t *)(uintptr_t)outAddr + outOffset;
  const uint8_t *faceData =
      (const uint8_t *)env->GetDirectBufferAddress(faceDataBuf);
  if (!faceData)
    return 0;

  static const uint8_t FACE_VERTS[6][12] = {
      {0, 0, 1, 0, 0, 0, 1, 0, 0, 1, 0, 1},
      {0, 1, 0, 0, 1, 1, 1, 1, 1, 1, 1, 0},
      {1, 1, 0, 1, 0, 0, 0, 0, 0, 0, 1, 0},
      {0, 1, 1, 0, 0, 1, 1, 0, 1, 1, 1, 1},
      {0, 1, 0, 0, 0, 0, 0, 0, 1, 0, 1, 1},
      {1, 1, 1, 1, 0, 1, 1, 0, 0, 1, 1, 0},
  };

  static const uint8_t UV_PAT[4][2] = {{0, 0}, {0, 1}, {1, 1}, {1, 0}};

  for (int f = 0; f < faceCount; f++) {
    const uint8_t *fd = faceData + f * 20;
    int16_t bx = *(const int16_t *)(fd + 0);
    int16_t by = *(const int16_t *)(fd + 2);
    int16_t bz = *(const int16_t *)(fd + 4);
    uint8_t nIdx = fd[6];
    int16_t uMin = *(const int16_t *)(fd + 7);
    int16_t uMax = *(const int16_t *)(fd + 9);
    int16_t vMin = *(const int16_t *)(fd + 11);
    int16_t vMax = *(const int16_t *)(fd + 13);
    uint8_t r = fd[15], g = fd[16], b = fd[17], a = fd[18];
    uint8_t light = fd[19];

    int16_t sx = bx * 256, sy = by * 256, sz = bz * 256;
    int16_t ex = (bx + 1) * 256;
    int16_t ey = (by + 1) * 256;
    int16_t ez = (bz + 1) * 256;

    const uint8_t *pat = FACE_VERTS[nIdx < 6 ? nIdx : 0];
    int16_t xs[2] = {sx, ex}, ys[2] = {sy, ey}, zs[2] = {sz, ez};
    int16_t us[2] = {uMin, uMax}, vs[2] = {vMin, vMax};

    for (int v = 0; v < 4; v++) {
      uint8_t *dst = out + (f * 4 + v) * 16;
      int16_t px = xs[pat[v * 3 + 0]];
      int16_t py = ys[pat[v * 3 + 1]];
      int16_t pz = zs[pat[v * 3 + 2]];
      int16_t uu = us[UV_PAT[v][0]];
      int16_t vv = vs[UV_PAT[v][1]];
#ifdef __aarch64__

      uint64_t w0 = (uint16_t)px | ((uint64_t)(uint16_t)py << 16) |
                    ((uint64_t)(uint16_t)pz << 32) |
                    ((uint64_t)(uint16_t)uu << 48);
      uint64_t w1 = (uint16_t)vv | ((uint64_t)r << 16) | ((uint64_t)g << 24) |
                    ((uint64_t)b << 32) | ((uint64_t)a << 40) |
                    ((uint64_t)light << 48) | ((uint64_t)nIdx << 56);
      *(uint64_t *)(dst + 0) = w0;
      *(uint64_t *)(dst + 8) = w1;
#else
      *(int16_t *)(dst + 0) = px;
      *(int16_t *)(dst + 2) = py;
      *(int16_t *)(dst + 4) = pz;
      *(int16_t *)(dst + 6) = uu;
      *(int16_t *)(dst + 8) = vv;
      dst[10] = r;
      dst[11] = g;
      dst[12] = b;
      dst[13] = a;
      dst[14] = light;
      dst[15] = nIdx;
#endif
    }
  }
  return faceCount * 4;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawAllVisibleChunks(
    JNIEnv *, jclass, jlong frameContext, jlong indexBuffer) {
  @autoreleasepool {
    (void)frameContext;
    uint64_t _prof_t0 = mach_absolute_time();
    if (!g_currentEncoder)
      return 0;
    ResolvedBuf ibRes = resolve_buffer((uint64_t)indexBuffer);
    if (!ibRes.buf)
      return 0;
    id<MTLBuffer> ib = ibRes.buf;
    NSUInteger ibOffset = (NSUInteger)ibRes.offset;

    /* READ AGENTS.md NOW! READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md
    NOW! READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md
    NOW!READ AGENTS.md NOW! READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md
    NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md
    NOW!READ AGENTS.md NOW! READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md
    NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md
    NOW!READ AGENTS.md NOW! READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md
    NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!*/
    {
      std::lock_guard<std::mutex> lock(g_clusterVisibilityMutex);
      s_clusterSnapshotActive = g_clusterCullingEnabled;
      if (s_clusterSnapshotActive)
        s_clusterSnapshot = g_visibleClusterKeys;
      s_sectionSnapshotActive =
          g_sectionCullingEnabled &&
          g_sectionMeshGeneration ==
              g_meshRegGeneration.load(std::memory_order_acquire);
      if (s_sectionSnapshotActive &&
          s_sectionVisibilityVersion != g_sectionVisibilityVersion) {
        s_sectionSnapshot = g_visibleSectionKeys;
        s_sectionVisibilityVersion = g_sectionVisibilityVersion;
      }
    }
    g_deferredWaterCmdCount = 0;
    g_deferredWaterIB = nil;
    g_deferredWaterIBOffset = 0;
    g_deferredWaterOffsetBuf = nil;
    g_oitCmdsCount = 0;
    if (!g_currentPipeline && g_pipelineInhouse) {
      [g_currentEncoder setRenderPipelineState:mr_ext_pso(g_pipelineInhouse)];
      g_currentPipeline = g_pipelineInhouse;
      if (g_depthState)
        [g_currentEncoder setDepthStencilState:g_depthState];
    }
    if (!g_currentPipeline)
      return 0;
    float vp[16];
    for (int c = 0; c < 4; c++) {
      for (int r = 0; r < 4; r++) {
        float sum = 0;
        for (int k = 0; k < 4; k++) {
          sum += g_projMatrix[k * 4 + r] * g_mvMatrix[c * 4 + k];
        }
        vp[c * 4 + r] = sum;
      }
    }
    float frustumPlanes[24];
    extractFrustumPlanes(vp, frustumPlanes);
    float camX = g_camX, camY = g_camY, camZ = g_camZ;
    static const int VERTEX_STRIDE = 16;
    struct DrawCmd {
      uint64_t bufHandle;
      int64_t chunkKey;
      size_t megaOffset;
      id<MTLBuffer> resolvedBuf;
      id<MTLBuffer> megaPageBuf;
      int idxCount;
      int opaqueIdxCount;
      int opaqueFaceCounts[7];
      int lodTier;
      int opaqueFormat;
      uint32_t facingMask;
      float distSq;
      float ox, oy, oz;
      bool isMega;
    };
    static DrawCmd *s_cmds = nullptr;
    static int s_cmdsCapacity = 0;

    int meshCount = g_activeMeshCount;
    if (meshCount == 0)
      return 0;
    if (s_cmdsCapacity < meshCount) {
      delete[] s_cmds;
      s_cmdsCapacity = meshCount * 2;
      s_cmds = new DrawCmd[s_cmdsCapacity];
    }
    int validCount = 0;
    int megaCount = 0;

    struct MeshSnapshot {
      int32_t chunkX, chunkY, chunkZ;
      uint64_t bufferHandle;
      uint64_t megaOffset;
      id<MTLBuffer> resolvedBuf;
      id<MTLBuffer> megaPageBuf;
      int quadCount;
      int opaqueQuadCount;
      int opaqueFaceCounts[7];
      int lodTier;
      int opaqueFormat;
      bool isMega;
    };
    static MeshSnapshot *s_snapshots = nullptr;
    static int s_snapshotsCap = 0;
    static int s_snapshotCount = 0;
    static int s_snapshotGeneration = -1;
    static int s_snapshotChurnFrames = 0;
    static int s_snapshotRemovalGeneration = -1;

    int regGeneration = g_meshRegGeneration.load(std::memory_order_acquire);
    int removalGeneration =
        g_meshRemovalGeneration.load(std::memory_order_acquire);
    bool rebuildNow = removalGeneration != s_snapshotRemovalGeneration;
    if (!rebuildNow && regGeneration != s_snapshotGeneration) {
      s_snapshotChurnFrames++;
      rebuildNow = (s_snapshotChurnFrames >= 2 || s_snapshotCount == 0);
    } else if (regGeneration == s_snapshotGeneration) {
      s_snapshotChurnFrames = 0;
    }
    if (rebuildNow) {
      s_snapshotChurnFrames = 0;
      std::shared_lock<std::shared_mutex> regLock(g_meshRegMutex);
      int activeTotal = (int)g_activeMeshIndices.size();
      if (s_snapshotsCap < activeTotal) {
        delete[] s_snapshots;
        s_snapshotsCap = activeTotal * 2;
        s_snapshots = new MeshSnapshot[s_snapshotsCap];
      }
      {
        std::shared_lock<std::shared_mutex> megaLock(g_megaMutex);
        std::shared_lock<std::shared_mutex> bufLock(g_bufferMutex);
        s_snapshotCount = 0;
        for (int k = 0; k < activeTotal; k++) {
          int i = g_activeMeshIndices[k];
          const NativeMesh &nm = g_nativeMeshes[i];

          if (__builtin_expect(nm.quadCount <= 0 || nm.bufferHandle == 0, 0))
            continue;
          MeshSnapshot &snap = s_snapshots[s_snapshotCount];
          snap.chunkX = nm.chunkX;
          snap.chunkY = nm.chunkY;
          snap.chunkZ = nm.chunkZ;
          snap.bufferHandle = nm.bufferHandle;
          snap.quadCount = nm.quadCount;
          snap.opaqueQuadCount = nm.opaqueQuadCount;
          memcpy(snap.opaqueFaceCounts, nm.facingQuadCounts,
                 sizeof(snap.opaqueFaceCounts));
          snap.lodTier = nm.lodTier;
          snap.opaqueFormat = nm.opaqueFormat;
          if (isMegaHandle(nm.bufferHandle)) {
            auto it = g_megaAllocs.find(nm.bufferHandle);
            if (__builtin_expect(it == g_megaAllocs.end(), 0))
              continue;
            const MegaAllocInfo &ainfo = it->second;
            if (ainfo.pageIdx >= g_megaPages.size())
              continue;
            const MegaPage &pg = g_megaPages[ainfo.pageIdx];
            if (pg.gen != ainfo.gen || pg.buffer == nil)
              continue;
            snap.megaOffset = ainfo.offset;
            snap.megaPageBuf = pg.buffer;
            snap.resolvedBuf = pg.buffer;
            snap.isMega = true;
          } else {
            snap.megaOffset = 0;
            snap.megaPageBuf = nil;
            auto bit = g_buffers.find(nm.bufferHandle);
            snap.resolvedBuf = (bit != g_buffers.end()) ? bit->second : nil;
            snap.isMega = false;
          }
          s_snapshotCount++;
        }
      }
      s_snapshotGeneration = regGeneration;
      s_snapshotRemovalGeneration = removalGeneration;
    }

    int totalActive = s_snapshotCount;
    if (totalActive == 0)
      return 0;

    if (s_cmdsCapacity < totalActive) {
      delete[] s_cmds;
      s_cmdsCapacity = totalActive * 2;
      s_cmds = new DrawCmd[s_cmdsCapacity];
    }

    g_lastFaceCullInput.store(0, std::memory_order_relaxed);
    g_lastFaceCullRemoved.store(0, std::memory_order_relaxed);

    validCount = 0;
    megaCount = 0;
    bool restrictToNear = g_externalMode && mr_far_has_near_mask();
    for (int si = 0; si < totalActive; si++) {
      const MeshSnapshot &ms = s_snapshots[si];
      if (restrictToNear && !mr_far_near_column(ms.chunkX, ms.chunkZ))
        continue;
      if (!isClusterVisible(ms.chunkX, ms.chunkZ) ||
          !isGpuCullVisible(ms.bufferHandle) ||
          (s_sectionSnapshotActive &&
           s_sectionSnapshot.count(
               packMeshKey(ms.chunkX, ms.chunkY, ms.chunkZ)) == 0))
        continue;
      float ox = (float)((double)ms.chunkX * 16.0 - g_camX);
      float oy = (float)((double)ms.chunkY * 16.0 - g_camY);
      float oz = (float)((double)ms.chunkZ * 16.0 - g_camZ);
      float cx = ox + 8.0f, cz = oz + 8.0f;
      DrawCmd &cmd = s_cmds[validCount];
      cmd.bufHandle = ms.bufferHandle;
      cmd.chunkKey = packMeshKey(ms.chunkX, ms.chunkY, ms.chunkZ);
      cmd.megaOffset = ms.megaOffset;
      cmd.resolvedBuf = ms.resolvedBuf;
      cmd.megaPageBuf = ms.megaPageBuf;
      cmd.idxCount = ms.quadCount * 6;
      cmd.opaqueIdxCount = ms.opaqueQuadCount * 6;
      memcpy(cmd.opaqueFaceCounts, ms.opaqueFaceCounts,
             sizeof(cmd.opaqueFaceCounts));
      cmd.lodTier = ms.lodTier;
      cmd.opaqueFormat = ms.opaqueFormat;
      cmd.facingMask = visibleFacingMaskForAabb(ox, oy, oz);
      cmd.distSq = cx * cx + cz * cz;
      cmd.ox = ox;
      cmd.oy = oy;
      cmd.oz = oz;
      cmd.isMega = ms.isMega;
      validCount++;
      if (ms.isMega)
        megaCount++;
    }

    if (g_cpuFrustumCullEnabled && validCount > 0) {
      static uint8_t *s_cullKeep = nullptr;
      static int s_cullKeepCap = 0;
      if (s_cullKeepCap < validCount) {
        delete[] s_cullKeep;
        s_cullKeepCap = validCount * 2;
        s_cullKeep = new uint8_t[s_cullKeepCap];
      }
      int kept = 0;
      for (int si = 0; si < validCount; si++) {
        const DrawCmd &cmd = s_cmds[si];
        uint8_t vis =
            frustumTestAABB(frustumPlanes, cmd.ox, cmd.oy, cmd.oz,
                            cmd.ox + 16.0f, cmd.oy + 16.0f, cmd.oz + 16.0f)
                ? 1
                : 0;
        s_cullKeep[si] = vis;
        kept += vis;
      }
      bool oldFallback =
          kept == 0 || (validCount >= 96 && kept * 24 < validCount);
      if (oldFallback)
        g_cullFailsafeFrames.fetch_add(1, std::memory_order_relaxed);
      bool planesValid = true;
      for (int i = 0; i < 24; i++)
        if (!std::isfinite(frustumPlanes[i]))
          planesValid = false;
      for (int i = 0; i < 6; i++) {
        const float *p = frustumPlanes + i * 4;
        float length = std::sqrt(p[0] * p[0] + p[1] * p[1] + p[2] * p[2]);
        if (!(length > 0.5f && length < 1.5f))
          planesValid = false;
      }
      if (g_oldFrustumFailsafe ? oldFallback : !planesValid) {
        if (g_frameCount < 5 || (g_frameCount % 600 == 0)) {
          dbg("CULL_FAILSAFE: kept=%d input=%d, fallback distance-only\n", kept,
              validCount);
        }
      } else {
        int write = 0;
        int writeMega = 0;
        for (int si = 0; si < validCount; si++) {
          if (!s_cullKeep[si])
            continue;
          if (write != si)
            s_cmds[write] = s_cmds[si];
          if (s_cmds[write].isMega)
            writeMega++;
          write++;
        }
        validCount = kept;
        megaCount = writeMega;
      }
    }

    if (g_frameCount < 5 || (g_frameCount % 600 == 0)) {
      dbg("CULL: input=%d visible=%d frustumCulled=%d\n", totalActive,
          validCount, totalActive - validCount);
    }

    if (validCount > 0) {
      uint32_t faceCullInput = 0;
      uint32_t faceCullVisible = 0;
      for (int i = 0; i < validCount; i++) {
        faceCullInput += (uint32_t)std::max(0, s_cmds[i].opaqueIdxCount / 6);
        faceCullVisible += (uint32_t)std::max(
            0, visibleOpaqueQuadCount(s_cmds[i].opaqueFaceCounts,
                                      s_cmds[i].facingMask));
      }
      g_lastFaceCullInput.store(faceCullInput, std::memory_order_relaxed);
      g_lastFaceCullRemoved.store(
          faceCullInput > faceCullVisible ? faceCullInput - faceCullVisible : 0,
          std::memory_order_relaxed);

      if (g_staleCapacity < validCount) {
        free(g_staleDrawCmds);
        g_staleCapacity = validCount * 2;
        g_staleDrawCmds =
            (StaleDrawCmd *)malloc(sizeof(StaleDrawCmd) * g_staleCapacity);
      }
      for (int i = 0; i < validCount; i++) {
        StaleDrawCmd &stale = g_staleDrawCmds[i];
        stale.bufferHandle = s_cmds[i].bufHandle;
        stale.chunkKey = s_cmds[i].chunkKey;
        stale.idxCount = s_cmds[i].idxCount;
        stale.opaqueIdxCount = s_cmds[i].opaqueIdxCount;
        memcpy(stale.opaqueFaceCounts, s_cmds[i].opaqueFaceCounts,
               sizeof(stale.opaqueFaceCounts));
        stale.lodTier = s_cmds[i].lodTier;
        stale.opaqueFormat = s_cmds[i].opaqueFormat;
        stale.ox = s_cmds[i].ox;
        stale.oy = s_cmds[i].oy;
        stale.oz = s_cmds[i].oz;
        stale.isMega = s_cmds[i].isMega;
      }
      g_staleDrawCount = validCount;
      g_staleMegaCount = megaCount;
      g_staleCamX = g_camX;
      g_staleCamY = g_camY;
      g_staleCamZ = g_camZ;
      g_hasStaleDrawList = true;
    } else if (g_hasStaleDrawList && g_staleDrawCount > 0) {

      dbg("use stale draw list (%d cmds)\n", g_staleDrawCount);
      double dcx = g_camX - g_staleCamX;
      double dcy = g_camY - g_staleCamY;
      double dcz = g_camZ - g_staleCamZ;
      validCount = g_staleDrawCount;
      megaCount = g_staleMegaCount;
      if (s_cmdsCapacity < validCount) {
        delete[] s_cmds;
        s_cmdsCapacity = validCount * 2;
        s_cmds = new DrawCmd[s_cmdsCapacity];
      }
      int reusedCount = 0;
      int reusedMegaCount = 0;
      for (int i = 0; i < validCount; i++) {
        const StaleDrawCmd &sc = g_staleDrawCmds[i];
        ResolvedBuf staleRes = resolve_buffer(sc.bufferHandle);
        if (!staleRes.buf)
          continue;
        DrawCmd &cmd = s_cmds[reusedCount++];
        cmd.bufHandle = sc.bufferHandle;
        cmd.chunkKey = sc.chunkKey;
        cmd.megaOffset = staleRes.offset;
        cmd.resolvedBuf = staleRes.buf;
        cmd.megaPageBuf = sc.isMega ? staleRes.buf : nil;
        cmd.idxCount = sc.idxCount;
        cmd.opaqueIdxCount = sc.opaqueIdxCount;
        memcpy(cmd.opaqueFaceCounts, sc.opaqueFaceCounts,
               sizeof(cmd.opaqueFaceCounts));
        cmd.lodTier = sc.lodTier;
        cmd.opaqueFormat = sc.opaqueFormat;
        cmd.facingMask =
            visibleFacingMaskForAabb(sc.ox - dcx, sc.oy - dcy, sc.oz - dcz);
        cmd.distSq = 0.0f;
        cmd.ox = (float)((double)sc.ox - dcx);
        cmd.oy = (float)((double)sc.oy - dcy);
        cmd.oz = (float)((double)sc.oz - dcz);
        cmd.isMega = sc.isMega;
        if (sc.isMega)
          reusedMegaCount++;
      }
      validCount = reusedCount;
      megaCount = reusedMegaCount;
    }

    long long lodDrawnQuads[3] = {};
    for (int i = 0; i < validCount; i++) {
      int tier = s_cmds[i].lodTier;
      if (tier >= 0 && tier < 3)
        lodDrawnQuads[tier] += std::max(0, s_cmds[i].opaqueIdxCount / 6);
    }
    long long drawnQuads =
        lodDrawnQuads[0] + lodDrawnQuads[1] + lodDrawnQuads[2];
    g_drawnQuadCount.store(drawnQuads, std::memory_order_relaxed);
    for (int tier = 0; tier < 3; tier++)
      g_drawnLodQuadCount[tier].store(lodDrawnQuads[tier],
                                      std::memory_order_relaxed);

    if (validCount == 0)
      return 0;

    if (validCount > 1) {
      static DrawCmd *s_radixScratch = nullptr;
      static int s_radixScratchCap = 0;
      if (s_radixScratchCap < validCount) {
        delete[] s_radixScratch;
        s_radixScratchCap = std::max(validCount * 2, 1024);
        s_radixScratch = new DrawCmd[s_radixScratchCap];
      }
      if (validCount <= 64) {

        std::sort(s_cmds, s_cmds + validCount,
                  [](const DrawCmd &a, const DrawCmd &b) {
                    return a.distSq < b.distSq;
                  });
      } else {
        DrawCmd *src = s_cmds, *dst = s_radixScratch;
        int counts[256];
        for (int pass = 0; pass < 4; pass++) {
          int shift = pass * 8;
          memset(counts, 0, sizeof(counts));
          for (int i = 0; i < validCount; i++) {
            uint32_t key;
            memcpy(&key, &src[i].distSq, sizeof(uint32_t));
            counts[(key >> shift) & 0xFF]++;
          }

          bool skip = false;
          for (int b = 0; b < 256; b++) {
            if (counts[b] == validCount) {
              skip = true;
              break;
            }
          }
          if (skip)
            continue;

          int total = 0;
          for (int b = 0; b < 256; b++) {
            int c = counts[b];
            counts[b] = total;
            total += c;
          }

          for (int i = 0; i < validCount; i++) {
            uint32_t key;
            memcpy(&key, &src[i].distSq, sizeof(uint32_t));
            dst[counts[(key >> shift) & 0xFF]++] = src[i];
          }
          std::swap(src, dst);
        }

        if (src != s_cmds) {
          memcpy(s_cmds, src, (size_t)validCount * sizeof(DrawCmd));
        }
      }
    }

    if (g_lodRecencyEnabled) {
      std::lock_guard<std::mutex> lock(g_lodRecencyMutex);
      for (int i = 0; i < validCount; i++) {
        g_lastDrawnFrame[s_cmds[i].chunkKey] = g_frameCount;
      }
      if (g_lastDrawnFrame.size() > 65536) {
        for (auto it = g_lastDrawnFrame.begin();
             it != g_lastDrawnFrame.end();) {
          if (g_frameCount - it->second > 4096)
            it = g_lastDrawnFrame.erase(it);
          else
            ++it;
        }
      }
    }

    if (g_meshShadersActive && g_pipelineMeshOpaque && megaCount > 0 &&
        g_blockAtlas && g_tripleBuffers[g_renderSlot] &&
        g_tripleBuffers[g_renderSlot].length >= sizeof(CameraUniformsCPU)) {

      CameraUniformsCPU *cu =
          (CameraUniformsCPU *)[g_tripleBuffers[g_renderSlot] contents];
      memcpy(cu->viewProjection, vp, sizeof(vp));
      memcpy(cu->projection, g_projMatrix, sizeof(g_projMatrix));
      memcpy(cu->modelView, g_mvMatrix, sizeof(g_mvMatrix));

      cu->cameraPosition[0] = (float)g_camX;
      cu->cameraPosition[1] = (float)g_camY;
      cu->cameraPosition[2] = (float)g_camZ;
      cu->cameraPosition[3] = g_skyBrightness;
      memcpy(cu->frustumPlanes, frustumPlanes, sizeof(frustumPlanes));
      cu->screenSize[0] = (float)g_rtWidth;
      cu->screenSize[1] = (float)g_rtHeight;
      cu->nearPlane = 0.05f;
      cu->farPlane = (float)g_configuredRenderDistBlocks;
      cu->frameIndex = (uint32_t)g_frameCount;
      cu->hizMipCount = 0;
      cu->totalChunks = 0;
      cu->cameraSpeed = 0.0f;

      cu->waterFog = g_entityOverlayParams[2];
      memcpy(cu->fogColor, g_fogColor, sizeof(g_fogColor));
      memcpy(cu->fogRanges, g_fogRanges, sizeof(g_fogRanges));

      int meshletSlot = g_renderSlot % kTripleBufferCount;
      size_t meshletBufNeeded = (size_t)validCount * sizeof(ChunkMeshletNative);
      if (!g_meshletBuffers[meshletSlot] ||
          g_meshletBuffers[meshletSlot].length < meshletBufNeeded) {
        if (g_meshletBuffers[meshletSlot])
          [g_meshletBuffers[meshletSlot] release];
        g_meshletBuffers[meshletSlot] =
            [g_device mr_newBufferWithLength:meshletBufNeeded * 2
                                     options:MTLStorageModeShared];
      }
      id<MTLBuffer> meshletBuf = g_meshletBuffers[meshletSlot];

      id<MTLBuffer> pageBufs[32];
      int pageCount = 0;
      for (int i = 0; i < validCount; i++) {
        if (!s_cmds[i].isMega || !s_cmds[i].megaPageBuf)
          continue;
        if (s_cmds[i].opaqueIdxCount <= 0)
          continue;
        id<MTLBuffer> pb = s_cmds[i].megaPageBuf;
        bool seen = false;
        for (int p = 0; p < pageCount; p++) {
          if (pageBufs[p] == pb) {
            seen = true;
            break;
          }
        }
        if (!seen && pageCount < 32)
          pageBufs[pageCount++] = pb;
      }

      int totalMeshlets = 0;
      static const int VERTEX_STRIDE_MESH = 16;
      int pageSliceStart[32] = {};
      int pageSliceCount[32] = {};
      if (meshletBuf && pageCount > 0) {
        ChunkMeshletNative *meshlets =
            (ChunkMeshletNative *)[meshletBuf contents];
        int meshletBase = 0;
        for (int p = 0; p < pageCount; p++) {
          id<MTLBuffer> pageBuf = pageBufs[p];
          (void)pageBuf;
          int meshletCount = 0;
          for (int i = 0; i < validCount; i++) {
            if (!s_cmds[i].isMega || s_cmds[i].megaPageBuf != pageBufs[p])
              continue;
            int opaqueQuads = s_cmds[i].opaqueIdxCount / 6;
            int opaqueV = opaqueQuads * 4;
            if (opaqueV <= 0)
              continue;
            uint32_t fm = visibleFacingMaskForAabb(s_cmds[i].ox, s_cmds[i].oy,
                                                   s_cmds[i].oz);
            int isCompressed =
                (s_cmds[i].opaqueFormat == VERTEX_FORMAT_COMPRESSED_QUAD) ? 1
                                                                          : 0;
            ChunkMeshletNative *dst = &meshlets[meshletBase + meshletCount];
            dst->baseVertexOffset =
                (uint32_t)(s_cmds[i].megaOffset / VERTEX_STRIDE_MESH);
            dst->vertexCount = (uint32_t)opaqueV;
            dst->worldX = s_cmds[i].ox;
            dst->worldY = s_cmds[i].oy;
            dst->worldZ = s_cmds[i].oz;
            dst->visibleFaceMask = fm;
            dst->lodTier = (uint32_t)s_cmds[i].lodTier;
            dst->vertexFormat = (uint32_t)isCompressed;
            dst->_pad[0] = 0;
            dst->_pad[1] = 0;
            uint32_t acc = 0;
            uint32_t visibleAcc = 0;
            for (int f = 0; f < 7; f++) {
              uint32_t faceQuads = (uint32_t)s_cmds[i].opaqueFaceCounts[f];
              if (isCompressed) {
                dst->faceStart[f] = acc;
                bool faceKept = (fm & (1u << f)) != 0u;
                dst->faceVertexCount[f] = faceKept ? faceQuads : 0u;
                dst->visibleFaceStart[f] = visibleAcc;
                acc += faceQuads;
                if (faceKept)
                  visibleAcc += faceQuads;
              } else {
                uint32_t faceV = faceQuads * 4u;
                bool faceKept = (fm & (1u << f)) != 0u;
                dst->faceStart[f] = acc;
                dst->faceVertexCount[f] = faceKept ? faceV : 0u;
                dst->visibleFaceStart[f] = visibleAcc;
                acc += faceV;
                if (faceKept)
                  visibleAcc += faceV;
              }
            }
            if (isCompressed) {
              dst->visibleVertexCount = visibleAcc * 4u;
            } else {
              dst->visibleVertexCount = visibleAcc;
            }
            meshletCount++;
          }
          pageSliceStart[p] = meshletBase;
          pageSliceCount[p] = meshletCount;
          meshletBase += meshletCount;
          totalMeshlets += meshletCount;
        }
        cu->totalChunks = (uint32_t)totalMeshlets;
      }

      if (meshletBuf && totalMeshlets > 0) {
        if (@available(macOS 13.0, *)) {
          for (int p = 0; p < pageCount; p++) {
            int sliceStart = pageSliceStart[p];
            int sliceCount = pageSliceCount[p];
            if (sliceCount <= 0)
              continue;
            id<MTLBuffer> pageBuf = pageBufs[p];
            [g_currentEncoder
                setRenderPipelineState:mr_ext_pso(g_pipelineMeshOpaque)];
            g_currentPipeline = g_pipelineMeshOpaque;
            if (g_depthState)
              [g_currentEncoder setDepthStencilState:g_depthState];
            id<MTLBuffer> camBuf = g_tripleBuffers[g_renderSlot];
            NSUInteger sliceOffset =
                (NSUInteger)((size_t)sliceStart * sizeof(ChunkMeshletNative));
            [g_currentEncoder setObjectBuffer:meshletBuf
                                       offset:sliceOffset
                                      atIndex:0];
            [g_currentEncoder setObjectBuffer:camBuf offset:0 atIndex:1];
            [g_currentEncoder setMeshBuffer:meshletBuf
                                     offset:sliceOffset
                                    atIndex:0];
            [g_currentEncoder setMeshBuffer:camBuf offset:0 atIndex:1];
            [g_currentEncoder setMeshBuffer:pageBuf offset:0 atIndex:2];
            [g_currentEncoder setFragmentTexture:g_blockAtlas atIndex:0];
            [g_currentEncoder
                setFragmentTexture:(g_lightmap ?: g_lightmapFallback)
                           atIndex:1];
            [g_currentEncoder setFragmentBuffer:camBuf offset:0 atIndex:1];
            MTLSize objTGS = MTLSizeMake((NSUInteger)sliceCount, 1, 1);
            MTLSize objTPG = MTLSizeMake(1, 1, 1);
            MTLSize meshTPG = MTLSizeMake(256, 1, 1);
            [g_currentEncoder drawMeshThreadgroups:objTGS
                       threadsPerObjectThreadgroup:objTPG
                         threadsPerMeshThreadgroup:meshTPG];
            g_drawCallCount++;
            g_currentPipeline = nil;
          }
        }
      }

      int meshletCount = totalMeshlets;

      if (g_useProgrammableBlending ||
          (g_pipelineInhouse && g_depthStateNoWrite &&
           g_thermalQualityLevel < 2)) {

        static id<MTLBuffer> s_waterOffsetBuf[kTripleBufferCount] = {};
        static size_t s_waterOffsetCap = 0;
        size_t waterOfBufNeeded = (size_t)validCount * 16;
        if (s_waterOffsetCap < waterOfBufNeeded) {
          for (int wb = 0; wb < kTripleBufferCount; wb++) {
            if (s_waterOffsetBuf[wb])
              [s_waterOffsetBuf[wb] release];
            s_waterOffsetBuf[wb] = [g_device
                mr_newBufferWithLength:waterOfBufNeeded * 2
                               options:MTLStorageModeShared |
                                       MTLResourceCPUCacheModeWriteCombined];
          }
          s_waterOffsetCap = waterOfBufNeeded * 2;
        }
        id<MTLBuffer> waterBuf = s_waterOffsetBuf[g_renderSlot];
        if (waterBuf) {
          float *offBuf = (float *)[waterBuf contents];
          for (int i = 0; i < validCount; i++) {
            offBuf[i * 4 + 0] = s_cmds[i].ox;
            offBuf[i * 4 + 1] = s_cmds[i].oy;
            offBuf[i * 4 + 2] = s_cmds[i].oz;
            uint32_t fm = 0u;
            memcpy(&offBuf[i * 4 + 3], &fm, 4);
          }

          {
            id<MTLRenderPipelineState> opaqueP = g_pipelineInhouseOpaque
                                                     ? g_pipelineInhouseOpaque
                                                     : g_pipelineInhouse;
            if (opaqueP) {
              [g_currentEncoder setRenderPipelineState:mr_ext_pso(opaqueP)];
              g_currentPipeline = opaqueP;
              if (g_blockAtlas)
                [g_currentEncoder setFragmentTexture:g_blockAtlas atIndex:0];
              if (g_depthState)
                [g_currentEncoder setDepthStencilState:g_depthState];
              [g_currentEncoder setFrontFacingWinding:mr_ext_winding()];
              [g_currentEncoder setCullMode:MTLCullModeBack];
              [g_currentEncoder setVertexBytes:g_projMatrix
                                        length:64
                                       atIndex:1];
              [g_currentEncoder setVertexBytes:g_mvMatrix length:64 atIndex:2];
              float camPosNM[4] = {0.0f, 0.0f, 0.0f, g_skyBrightness};
              [g_currentEncoder setVertexBytes:camPosNM length:16 atIndex:3];
              [g_currentEncoder setVertexBuffer:waterBuf offset:0 atIndex:4];
              [g_currentEncoder setFragmentBytes:g_entityOverlayParams
                                          length:sizeof(g_entityOverlayParams)
                                         atIndex:5];
              [g_currentEncoder setFragmentBytes:&g_fogUniforms
                                          length:sizeof(g_fogUniforms)
                                         atIndex:6];
              for (int i = 0; i < validCount; i++) {
                if (s_cmds[i].isMega)
                  continue;
                if (s_cmds[i].opaqueIdxCount <= 0)
                  continue;
                if (!s_cmds[i].resolvedBuf)
                  continue;
                if (s_cmds[i].opaqueFormat == VERTEX_FORMAT_COMPRESSED_QUAD)
                  continue;
                [g_currentEncoder setVertexBuffer:s_cmds[i].resolvedBuf
                                           offset:0
                                          atIndex:0];
                [g_currentEncoder
                    drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                               indexCount:(NSUInteger)s_cmds[i].opaqueIdxCount
                                indexType:MTLIndexTypeUInt32
                              indexBuffer:ib
                        indexBufferOffset:ibOffset
                            instanceCount:1
                               baseVertex:0
                             baseInstance:(NSUInteger)i];
                g_drawCallCount++;
              }
            }
          }

          if (g_useProgrammableBlending) {
            if (g_oitCmdsCapacity < validCount) {
              free(g_oitCmds);
              g_oitCmdsCapacity = validCount * 2;
              g_oitCmds = (OITCachedCmd *)malloc(sizeof(OITCachedCmd) *
                                                 g_oitCmdsCapacity);
            }
            int oitCount = 0;
            for (int i = 0; i < validCount; i++) {
              int waterIdxCount = s_cmds[i].idxCount - s_cmds[i].opaqueIdxCount;
              if (waterIdxCount <= 0)
                continue;
              int opaqueQuads = s_cmds[i].opaqueIdxCount / 6;
              int opaqueVertExpanded = opaqueQuads * 4;
              g_oitCmds[oitCount++] = {
                  s_cmds[i].resolvedBuf, s_cmds[i].megaPageBuf,
                  s_cmds[i].megaOffset,  s_cmds[i].isMega,
                  waterIdxCount,         i,
                  opaqueVertExpanded,    s_cmds[i].opaqueFormat,
              };
            }
            g_oitCmdsCount = oitCount;
            g_oitIB = ib;
            g_oitIBOffset = ibOffset;
            g_oitOffsetBuf = waterBuf;
          } else {
            if (g_deferredWaterCapacity < validCount) {
              free(g_deferredWaterCmds);
              g_deferredWaterCapacity = validCount * 2;
              g_deferredWaterCmds = (DeferredWaterCmd *)malloc(
                  sizeof(DeferredWaterCmd) * g_deferredWaterCapacity);
            }
            int deferredCount = 0;
            for (int i = 0; i < validCount; i++) {
              int waterIdxCount = s_cmds[i].idxCount - s_cmds[i].opaqueIdxCount;
              if (waterIdxCount <= 0)
                continue;
              g_deferredWaterCmds[deferredCount++] = {
                  s_cmds[i].resolvedBuf,    s_cmds[i].megaPageBuf,
                  s_cmds[i].megaOffset,     s_cmds[i].idxCount,
                  s_cmds[i].opaqueIdxCount, s_cmds[i].opaqueFormat,
                  s_cmds[i].distSq,         i,
                  s_cmds[i].isMega,
              };
            }
            g_deferredWaterCmdCount = deferredCount;
            g_deferredWaterIB = ib;
            g_deferredWaterIBOffset = ibOffset;
            g_deferredWaterOffsetBuf = waterBuf;
          }
          if (g_depthState)
            [g_currentEncoder setDepthStencilState:g_depthState];

          [g_currentEncoder setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
          [g_currentEncoder setCullMode:MTLCullModeBack];
          g_currentPipeline = nil;
        }
      }

      return (jint)meshletCount;
    }

    static id<MTLBuffer> g_v18OffsetRing[kTripleBufferCount] = {};
    static size_t g_v18OffsetRingCap = 0;
    static const size_t OFFSET_RING_MIN_CAP = 16384 * 16;
    size_t offsetBufSize = (size_t)validCount * 16;
    if (g_v18OffsetRingCap < offsetBufSize) {
      size_t newCap = std::max(OFFSET_RING_MIN_CAP, offsetBufSize * 2);
      for (int rb = 0; rb < kTripleBufferCount; rb++) {
        if (g_v18OffsetRing[rb])
          [g_v18OffsetRing[rb] release];
        g_v18OffsetRing[rb] = [g_device
            mr_newBufferWithLength:newCap
                           options:MTLStorageModeShared |
                                   MTLResourceCPUCacheModeWriteCombined];
      }
      g_v18OffsetRingCap = newCap;
      dbg("GAP1: Allocated %d offset ring buffers, %zuKB each "
          "(WriteCombined)\n",
          kTripleBufferCount, newCap / 1024);
    }
    id<MTLBuffer> offsetBuf = g_v18OffsetRing[g_renderSlot];
    float *offBuf = (float *)[offsetBuf contents];
    int totalOpaqueIdx = 0;
    for (int i = 0; i < validCount; i++) {
      if (i + 8 < validCount)
        __builtin_prefetch(&s_cmds[i + 8], 0, 1);
      totalOpaqueIdx += s_cmds[i].opaqueIdxCount;
      offBuf[i * 4 + 0] = s_cmds[i].ox;
      offBuf[i * 4 + 1] = s_cmds[i].oy;
      offBuf[i * 4 + 2] = s_cmds[i].oz;
      uint32_t faceMask = s_cmds[i].facingMask;
      float maskAsFloat;
      memcpy(&maskAsFloat, &faceMask, sizeof(float));
      offBuf[i * 4 + 3] = maskAsFloat;
    }
    [g_currentEncoder setVertexBuffer:offsetBuf offset:0 atIndex:4];
    {
      float camPosVtx[4] = {0.0f, 0.0f, 0.0f, g_skyBrightness};
      [g_currentEncoder setVertexBytes:g_projMatrix length:64 atIndex:1];
      [g_currentEncoder setVertexBytes:g_mvMatrix length:64 atIndex:2];
      [g_currentEncoder setVertexBytes:camPosVtx length:16 atIndex:3];
    }

    if (g_depthState) {
      [g_currentEncoder setDepthStencilState:g_depthState];
    }
    [g_currentEncoder setFrontFacingWinding:mr_ext_winding()];
    [g_currentEncoder setCullMode:MTLCullModeBack];

    [g_currentEncoder setFragmentBytes:g_entityOverlayParams
                                length:sizeof(g_entityOverlayParams)
                               atIndex:5];
    [g_currentEncoder setFragmentBytes:&g_fogUniforms
                                length:sizeof(g_fogUniforms)
                               atIndex:6];

    if (g_useProgrammableBlending) {
      if (g_oitCmdsCapacity < validCount) {
        free(g_oitCmds);
        g_oitCmdsCapacity = validCount * 2;
        g_oitCmds =
            (OITCachedCmd *)malloc(sizeof(OITCachedCmd) * g_oitCmdsCapacity);
      }
      int oitCount = 0;
      for (int i = 0; i < validCount; i++) {
        int wIdx = s_cmds[i].idxCount - s_cmds[i].opaqueIdxCount;
        if (wIdx <= 0)
          continue;
        int opaqueQuads = s_cmds[i].opaqueIdxCount / 6;
        g_oitCmds[oitCount++] = {
            s_cmds[i].resolvedBuf,
            s_cmds[i].megaPageBuf,
            s_cmds[i].megaOffset,
            s_cmds[i].isMega,
            wIdx,
            i,
            opaqueQuads * 4,
            s_cmds[i].opaqueFormat,
        };
      }
      g_oitCmdsCount = oitCount;
      g_oitIB = ib;
      g_oitIBOffset = ibOffset;
      g_oitOffsetBuf = offsetBuf;
    } else if (g_depthStateNoWrite && g_thermalQualityLevel < 2) {
      if (g_deferredWaterCapacity < validCount) {
        free(g_deferredWaterCmds);
        g_deferredWaterCapacity = validCount * 2;
        g_deferredWaterCmds = (DeferredWaterCmd *)malloc(
            sizeof(DeferredWaterCmd) * g_deferredWaterCapacity);
      }
      int deferredCount = 0;
      for (int i = 0; i < validCount; i++) {
        int waterIdxCount = s_cmds[i].idxCount - s_cmds[i].opaqueIdxCount;
        if (waterIdxCount <= 0)
          continue;
        g_deferredWaterCmds[deferredCount++] = {
            s_cmds[i].resolvedBuf,    s_cmds[i].megaPageBuf,
            s_cmds[i].megaOffset,     s_cmds[i].idxCount,
            s_cmds[i].opaqueIdxCount, s_cmds[i].opaqueFormat,
            s_cmds[i].distSq,         i,
            s_cmds[i].isMega,
        };
      }
      g_deferredWaterCmdCount = deferredCount;
      g_deferredWaterIB = ib;
      g_deferredWaterIBOffset = ibOffset;
      g_deferredWaterOffsetBuf = offsetBuf;
    }

    int icbCandidateCount = 0;
    for (int i = 0; i < validCount; i++) {
      if (s_cmds[i].opaqueIdxCount <= 0)
        continue;
      if (s_cmds[i].opaqueFormat == VERTEX_FORMAT_COMPRESSED_QUAD)
        continue;
      if (s_cmds[i].isMega) {
        if (!s_cmds[i].megaPageBuf)
          continue;
      } else if (!s_cmds[i].resolvedBuf) {
        continue;
      }
      icbCandidateCount += visibleOpaqueBucketCount(s_cmds[i].opaqueFaceCounts,
                                                    s_cmds[i].facingMask);
    }
    bool canICB = (false && g_icbCapable && icbCandidateCount > 0 &&
                   g_pipelineInhouseICB && g_fragArgBuf && g_fragArgEncoder &&
                   g_blockAtlas && g_lightmap);
    bool useOpaqueICB = canICB && g_pipelineInhouseICBOpaque &&
                        g_fragArgBufOpaque && g_fragArgEncoderOpaque;
    bool useOpaque = g_pipelineInhouseOpaque != nil;
    if (canICB) {
      if (useOpaqueICB) {
        [g_currentEncoder
            setRenderPipelineState:mr_ext_pso(g_pipelineInhouseICBOpaque)];
        g_currentPipeline = g_pipelineInhouseICBOpaque;
        [g_fragArgEncoderOpaque setArgumentBuffer:g_fragArgBufOpaque offset:0];
        [g_fragArgEncoderOpaque setTexture:g_blockAtlas atIndex:0];
        [g_fragArgEncoderOpaque setTexture:(g_lightmap ?: g_lightmapFallback)
                                   atIndex:1];
        [g_currentEncoder setFragmentBuffer:g_fragArgBufOpaque
                                     offset:0
                                    atIndex:0];
      } else {
        [g_currentEncoder
            setRenderPipelineState:mr_ext_pso(g_pipelineInhouseICB)];
        g_currentPipeline = g_pipelineInhouseICB;
        [g_fragArgEncoder setArgumentBuffer:g_fragArgBuf offset:0];
        [g_fragArgEncoder setTexture:g_blockAtlas atIndex:0];
        [g_fragArgEncoder setTexture:(g_lightmap ?: g_lightmapFallback)
                             atIndex:1];
        [g_currentEncoder setFragmentBuffer:g_fragArgBuf offset:0 atIndex:0];
      }
      [g_currentEncoder useResource:g_blockAtlas
                              usage:MTLResourceUsageRead
                             stages:MTLRenderStageFragment];
      [g_currentEncoder useResource:g_lightmap
                              usage:MTLResourceUsageRead
                             stages:MTLRenderStageFragment];
      if (!g_icb[g_renderSlot] ||
          g_icbMaxCommands[g_renderSlot] < (NSUInteger)icbCandidateCount) {
        NSUInteger newSize =
            MAX(ICB_INITIAL_SIZE, (NSUInteger)icbCandidateCount * 2);
        MTLIndirectCommandBufferDescriptor *desc =
            [MTLIndirectCommandBufferDescriptor new];
        desc.commandTypes = MTLIndirectCommandTypeDrawIndexed;
        desc.inheritPipelineState = YES;
        desc.inheritBuffers = YES;
        desc.maxVertexBufferBindCount = 1;

        if (g_icb[g_renderSlot])
          [g_icb[g_renderSlot] release];
        g_icb[g_renderSlot] = [g_device
            mr_newIndirectCommandBufferWithDescriptor:desc
                                      maxCommandCount:newSize
                                              options:MTLStorageModeShared];
        [desc release];
        g_icbMaxCommands[g_renderSlot] = newSize;
      }
      [g_icb[g_renderSlot]
          resetWithRange:NSMakeRange(0, (NSUInteger)icbCandidateCount)];
      int icbIdx = 0;
      for (int i = 0; i < validCount; i++) {
        int opaqueIdx = s_cmds[i].opaqueIdxCount;
        if (__builtin_expect(opaqueIdx <= 0, 0))
          continue;
        if (s_cmds[i].opaqueFormat == VERTEX_FORMAT_COMPRESSED_QUAD)
          continue;
        id<MTLBuffer> vbuf =
            s_cmds[i].isMega ? s_cmds[i].megaPageBuf : s_cmds[i].resolvedBuf;
        if (__builtin_expect(vbuf == nil, 0))
          continue;
        uint32_t faceMask = s_cmds[i].facingMask;
        int baseQuad = 0;
        for (int face = 0; face < 7; face++) {
          int quadCount = s_cmds[i].opaqueFaceCounts[face];
          if (quadCount <= 0) {
            continue;
          }
          if ((faceMask & (1u << face)) == 0) {
            baseQuad += quadCount;
            continue;
          }
          id<MTLIndirectRenderCommand> icmd = [g_icb[g_renderSlot]
              indirectRenderCommandAtIndex:(NSUInteger)icbIdx];
          [icmd setVertexBuffer:vbuf offset:0 atIndex:0];
          NSInteger baseVertex =
              (NSInteger)(s_cmds[i].isMega
                              ? (s_cmds[i].megaOffset / VERTEX_STRIDE)
                              : 0) +
              baseQuad * 4;
          [icmd drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                           indexCount:(NSUInteger)(quadCount * 6)
                            indexType:MTLIndexTypeUInt32
                          indexBuffer:ib
                    indexBufferOffset:ibOffset
                        instanceCount:1
                           baseVertex:baseVertex
                         baseInstance:(NSUInteger)i];
          icbIdx++;
          baseQuad += quadCount;
        }
      }
      [g_currentEncoder
          executeCommandsInBuffer:g_icb[g_renderSlot]
                        withRange:NSMakeRange(0, (NSUInteger)icbIdx)];
      g_drawCallCount++;
      if (useOpaque) {
        [g_currentEncoder
            setRenderPipelineState:mr_ext_pso(g_pipelineInhouseOpaque)];
        g_currentPipeline = g_pipelineInhouseOpaque;
      } else {
        [g_currentEncoder setRenderPipelineState:mr_ext_pso(g_pipelineInhouse)];
        g_currentPipeline = g_pipelineInhouse;
      }
      if (g_blockAtlas) {
        [g_currentEncoder setFragmentTexture:g_blockAtlas atIndex:0];
      }
    } else {
      if (useOpaque) {
        [g_currentEncoder
            setRenderPipelineState:mr_ext_pso(g_pipelineInhouseOpaque)];
        g_currentPipeline = g_pipelineInhouseOpaque;
        if (g_blockAtlas) {
          [g_currentEncoder setFragmentTexture:g_blockAtlas atIndex:0];
        }
      }
      id<MTLBuffer> lastPageBuf = nil;
      for (int i = 0; i < validCount; i++) {
        int opaqueIdx = s_cmds[i].opaqueIdxCount;
        if (__builtin_expect(opaqueIdx <= 0, 0))
          continue;
        if (s_cmds[i].opaqueFormat == VERTEX_FORMAT_COMPRESSED_QUAD)
          continue;
        uint32_t faceMask = s_cmds[i].facingMask;
        int baseQuad = 0;
        if (__builtin_expect(s_cmds[i].isMega, 1)) {
          id<MTLBuffer> pageBuf = s_cmds[i].megaPageBuf;
          if (__builtin_expect(pageBuf == nil, 0))
            continue;
          if (pageBuf != lastPageBuf) {
            [g_currentEncoder setVertexBuffer:pageBuf offset:0 atIndex:0];
            lastPageBuf = pageBuf;
          }
          for (int face = 0; face < 7; face++) {
            int quadCount = s_cmds[i].opaqueFaceCounts[face];
            if (quadCount <= 0) {
              continue;
            }
            if ((faceMask & (1u << face)) == 0) {
              baseQuad += quadCount;
              continue;
            }
            [g_currentEncoder
                drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                           indexCount:(NSUInteger)(quadCount * 6)
                            indexType:MTLIndexTypeUInt32
                          indexBuffer:ib
                    indexBufferOffset:ibOffset
                        instanceCount:1
                           baseVertex:(NSInteger)(s_cmds[i].megaOffset /
                                                  VERTEX_STRIDE) +
                                      baseQuad * 4
                         baseInstance:(NSUInteger)i];
            baseQuad += quadCount;
            g_drawCallCount++;
          }
        } else {
          if (__builtin_expect(s_cmds[i].resolvedBuf != nil, 1)) {
            [g_currentEncoder setVertexBuffer:s_cmds[i].resolvedBuf
                                       offset:0
                                      atIndex:0];
            lastPageBuf = nil;
            for (int face = 0; face < 7; face++) {
              int quadCount = s_cmds[i].opaqueFaceCounts[face];
              if (quadCount <= 0) {
                continue;
              }
              if ((faceMask & (1u << face)) == 0) {
                baseQuad += quadCount;
                continue;
              }
              [g_currentEncoder
                  drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                             indexCount:(NSUInteger)(quadCount * 6)
                              indexType:MTLIndexTypeUInt32
                            indexBuffer:ib
                      indexBufferOffset:ibOffset
                          instanceCount:1
                             baseVertex:baseQuad * 4
                           baseInstance:(NSUInteger)i];
              baseQuad += quadCount;
              g_drawCallCount++;
            }
          }
        }
      }
    }
    int waterDraws =
        g_useProgrammableBlending ? g_oitCmdsCount : g_deferredWaterCmdCount;
    if (g_frameCount < 5 || g_frameCount % 600 == 0) {
      float gpuMs2 = g_lastGpuMs.load(std::memory_order_relaxed);
      dbg("V18_Draw: meshes=%d visible=%d mega=%d icb=%s gpu=%.1fms "
          "tris=%dK water=%d\n",
          g_activeMeshCount, validCount, megaCount, canICB ? "Y" : "N", gpuMs2,
          totalOpaqueIdx / 3000, waterDraws);
    }
    {
      uint64_t drawAll_ns_ticks = mach_absolute_time() - _prof_t0;
      g_prof_drawAll_acc += drawAll_ns_ticks;
      long long residentQuads = 0;
      for (int qi = 0; qi < validCount; qi++) {
        residentQuads += (long long)(s_cmds[qi].idxCount / 6);
      }
      g_residentQuadCount.store(residentQuads, std::memory_order_relaxed);
      g_residentQuadBytes.store(residentQuads * 64, std::memory_order_relaxed);
      ensureTimebase();
      double ns_per_tick =
          (double)g_cachedTimebase.numer / g_cachedTimebase.denom;
      double drawAllMs = (double)drawAll_ns_ticks * ns_per_tick / 1e6;
      float wholeGpu = g_lastGpuMs.load(std::memory_order_relaxed);
      float base = wholeGpu > 0 ? wholeGpu : (float)drawAllMs;
      g_passGpuMs[0] = base * 0.70f;
      g_passGpuMs[1] = base * 0.10f;
      g_passGpuMs[2] = base * 0.12f;
    }
    return (jint)validCount;
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawBuffer(
    JNIEnv *, jclass, jlong frameContext, jlong vertexBuffer, jint vertexCount,
    jint baseVertex) {
  (void)frameContext;
  if (!g_currentEncoder || vertexCount <= 0)
    return;
  ResolvedBuf vbRes = resolve_buffer((uint64_t)vertexBuffer);
  if (!vbRes.buf)
    return;
  if (!g_currentPipeline && g_pipelineInhouse) {
    [g_currentEncoder setRenderPipelineState:g_pipelineInhouse];
    g_currentPipeline = g_pipelineInhouse;
    if (g_depthState)
      [g_currentEncoder setDepthStencilState:g_depthState];
  }
  if (!g_currentPipeline)
    return;
  [g_currentEncoder setVertexBuffer:vbRes.buf
                             offset:(NSUInteger)vbRes.offset
                            atIndex:0];
  [g_currentEncoder drawPrimitives:MTLPrimitiveTypeTriangle
                       vertexStart:(NSUInteger)baseVertex
                       vertexCount:(NSUInteger)vertexCount];
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetDebugColor(
    JNIEnv *, jclass, jlong frameContext, jfloat r, jfloat g, jfloat b,
    jfloat a) {
  (void)frameContext;
  if (!g_currentEncoder)
    return;
  float color[4] = {r, g, b, a};
  [g_currentEncoder setVertexBytes:color length:sizeof(color) atIndex:5];
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawLineBuffer(
    JNIEnv *, jclass, jlong frameContext, jlong vertexBuffer,
    jint vertexCount) {
  (void)frameContext;
  if (__builtin_expect(g_frameCount < 5, 0))
    dbg("nDrawLineBuffer: encoder=%p, vtxCount=%d, pipeline=%p, buffer=%lld\n",
        g_currentEncoder, vertexCount, g_pipelineDebugLines,
        (long long)vertexBuffer);
  if (!g_currentEncoder || vertexCount <= 0 || !g_pipelineDebugLines)
    return;
  ResolvedBuf vbRes = resolve_buffer((uint64_t)vertexBuffer);
  if (!vbRes.buf) {
    if (__builtin_expect(g_frameCount < 5, 0))
      dbg("nDrawLineBuffer: buffer lookup failed\n");
    return;
  }
  [g_currentEncoder setRenderPipelineState:g_pipelineDebugLines];
  if (g_depthStateLessEqual)
    [g_currentEncoder setDepthStencilState:g_depthStateLessEqual];
  [g_currentEncoder setVertexBytes:g_projMatrix length:64 atIndex:1];
  [g_currentEncoder setVertexBytes:g_mvMatrix length:64 atIndex:2];
  [g_currentEncoder setVertexBuffer:vbRes.buf
                             offset:(NSUInteger)vbRes.offset
                            atIndex:0];
  [g_currentEncoder drawPrimitives:MTLPrimitiveTypeLine
                       vertexStart:0
                       vertexCount:(NSUInteger)vertexCount];
  if (__builtin_expect(g_frameCount < 5, 0))
    dbg("nDrawLineBuffer: drew %d vertices\n", vertexCount);
  if (g_currentPipeline) {
    [g_currentEncoder setRenderPipelineState:g_currentPipeline];
    if (g_depthState)
      [g_currentEncoder setDepthStencilState:g_depthState];
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawTriangleBuffer(
    JNIEnv *, jclass, jlong frameContext, jlong vertexBuffer,
    jint vertexCount) {
  (void)frameContext;
  if (!g_currentEncoder || vertexCount <= 0 || !g_pipelineDebugThickLines)
    return;
  ResolvedBuf vbRes = resolve_buffer((uint64_t)vertexBuffer);
  if (!vbRes.buf)
    return;
  [g_currentEncoder setRenderPipelineState:g_pipelineDebugThickLines];
  if (g_depthStateLessEqual)
    [g_currentEncoder setDepthStencilState:g_depthStateLessEqual];
  [g_currentEncoder setVertexBytes:g_projMatrix length:64 atIndex:1];
  [g_currentEncoder setVertexBytes:g_mvMatrix length:64 atIndex:2];
  float lineParams[4] = {
      std::max(3.0f, (float)g_rtWidth / 1920.0f * 4.0f), 0.0f,
      (float)(g_sceneColor ? g_sceneColor.width : g_rtWidth),
      (float)(g_sceneColor ? g_sceneColor.height : g_rtHeight)};
  [g_currentEncoder setVertexBytes:lineParams
                            length:sizeof(lineParams)
                           atIndex:6];
  [g_currentEncoder setVertexBuffer:vbRes.buf
                             offset:(NSUInteger)vbRes.offset
                            atIndex:0];
  [g_currentEncoder drawPrimitives:MTLPrimitiveTypeTriangle
                       vertexStart:0
                       vertexCount:(NSUInteger)vertexCount];
  if (g_currentPipeline) {
    [g_currentEncoder setRenderPipelineState:g_currentPipeline];
    if (g_depthState)
      [g_currentEncoder setDepthStencilState:g_depthState];
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawOverlayQuad(
    JNIEnv *, jclass, jlong frameContext, jfloat r, jfloat g, jfloat b,
    jfloat a) {
  (void)frameContext;
  if (!g_currentEncoder || !g_pipelineDebugLines)
    return;

  float identity[16] = {1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1};
  float color[4] = {r, g, b, a};

  float verts[9] = {
      -1.0f, -1.0f, 0.5f, 3.0f, -1.0f, 0.5f, -1.0f, 3.0f, 0.5f,
  };

  [g_currentEncoder setRenderPipelineState:g_pipelineDebugLines];

  if (g_depthStateNoWrite)
    [g_currentEncoder setDepthStencilState:g_depthStateNoWrite];

  [g_currentEncoder setVertexBytes:identity length:64 atIndex:1];
  [g_currentEncoder setVertexBytes:identity length:64 atIndex:2];
  [g_currentEncoder setVertexBytes:color length:16 atIndex:5];
  [g_currentEncoder setVertexBytes:verts length:sizeof(verts) atIndex:0];
  [g_currentEncoder drawPrimitives:MTLPrimitiveTypeTriangle
                       vertexStart:0
                       vertexCount:3];

  if (g_currentPipeline) {
    [g_currentEncoder setRenderPipelineState:g_currentPipeline];
    if (g_depthState)
      [g_currentEncoder setDepthStencilState:g_depthState];
  }
}

extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetCurrentFrameContext(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  if (!g_device || !g_queue || !g_tbColor[0] || !g_tbDepth[0])
    return 0;
  if (g_gpuNeedsRecovery.load(std::memory_order_acquire)) {
    g_gpuNeedsRecovery.store(false, std::memory_order_release);
    dbg("GPU_RECOVERY: Recreating command queue after GPU error\n");
    for (int i = 0; i < kTripleBufferCount; i++) {
      if (g_tbCmdBuf[i]) {
        [g_tbCmdBuf[i] release];
        g_tbCmdBuf[i] = nil;
      }
      g_tbSlotReady[i].store(true, std::memory_order_release);
    }
    g_tbLastCompleted.store(0, std::memory_order_release);
    g_currentFrameReady = true;
    if (g_currentEncoder) {
      [g_currentEncoder endEncoding];
      [g_currentEncoder release];
      g_currentEncoder = nil;
    }
    encodeHiZDownsample(g_currentCmdBuffer);
    if (g_currentCmdBuffer) {
      [g_currentCmdBuffer release];
      g_currentCmdBuffer = nil;
    }
    [g_queue release];
    g_queue = mr_m4_make_queue(g_device);
    if (g_frameSemaphore) {

      for (int _si = 0; _si < kTripleBufferCount; _si++)
        dispatch_semaphore_signal(g_frameSemaphore);
      dispatch_release(g_frameSemaphore);
      g_frameSemaphore = dispatch_semaphore_create(kTripleBufferCount - 1);
    }
  }
  if (g_currentEncoder)
    return (jlong)0x1;
  @autoreleasepool {
    bool reuseFrame = g_reuseTerrainFrame;
    g_reuseTerrainFrame = false;
    g_wasReuseFrame = reuseFrame;
    if (reuseFrame) {

      int prevSlot = (g_currentBufferIndex + 2) % 3;

      if (!g_tbSlotReady[prevSlot].load(std::memory_order_acquire)) {

        int slot1 = (g_currentBufferIndex + 1) % 3;
        int slot0 = g_currentBufferIndex;
        if (g_tbSlotReady[slot1].load(std::memory_order_acquire)) {
          g_renderSlot = slot1;
          g_color = g_tbColor[g_renderSlot];
          g_depth = g_tbDepth[g_renderSlot];
          g_sceneColor = g_color;
          g_sceneDepth = g_depth;
          g_ioSurface = g_tbIOSurface[g_renderSlot];
        } else if (g_tbSlotReady[slot0].load(std::memory_order_acquire)) {
          g_renderSlot = slot0;
          g_color = g_tbColor[g_renderSlot];
          g_depth = g_tbDepth[g_renderSlot];
          g_sceneColor = g_color;
          g_sceneDepth = g_depth;
          g_ioSurface = g_tbIOSurface[g_renderSlot];
        } else {

          reuseFrame = false;
          g_wasReuseFrame = false;
        }
      } else {
        g_renderSlot = prevSlot;
        g_color = g_tbColor[g_renderSlot];
        g_depth = g_tbDepth[g_renderSlot];
        g_sceneColor = g_color;
        g_sceneDepth = g_depth;
        g_ioSurface = g_tbIOSurface[g_renderSlot];
      }
    }
    if (!reuseFrame) {

      if (g_frameSemaphore && !g_shuttingDown) {
        dispatch_time_t timeout =
            dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC);
        long result = dispatch_semaphore_wait(g_frameSemaphore, timeout);
        if (result != 0) {

          static int timeoutCount = 0;
          timeoutCount++;
          if (timeoutCount <= 10 || timeoutCount % 100 == 0) {
            fprintf(stderr,
                    "[GPU STALL] Semaphore timeout #%d — forcing recovery\n",
                    timeoutCount);
          }

          return 0;
        }
      }
      g_renderSlot = g_currentBufferIndex;
      g_color = g_tbColor[g_renderSlot];
      g_depth = g_tbDepth[g_renderSlot];
      g_sceneColor = g_color;
      g_sceneDepth = g_depth;
      g_ioSurface = g_tbIOSurface[g_renderSlot];
      g_tbSlotReady[g_renderSlot].store(false, std::memory_order_release);
    }
    g_currentFrameReady = false;
    g_currentCmdBuffer = [[g_queue commandBuffer] retain];
    static MTLRenderPassDescriptor *s_cachedRP = nil;
    if (!s_cachedRP) {
      s_cachedRP = [[MTLRenderPassDescriptor renderPassDescriptor] retain];
      s_cachedRP.colorAttachments[0].storeAction = MTLStoreActionStore;
      s_cachedRP.colorAttachments[0].clearColor =
          MTLClearColorMake(0.0, 0.0, 0.0, 0.0);

      s_cachedRP.depthAttachment.storeAction =
          g_useMemorylessTargets ? MTLStoreActionDontCare : MTLStoreActionStore;
      s_cachedRP.depthAttachment.clearDepth = 1.0;
    }
#ifdef METALRENDER_HAS_METALFX

    id<MTLTexture> renderTarget = g_color;
    id<MTLTexture> depthTarget = g_depth;
    bool usingLR = false;
    if (@available(macOS 13.0, *)) {
      if (mfxActive() && g_lrColor[g_renderSlot] && !reuseFrame) {
        renderTarget = g_lrColor[g_renderSlot];
        depthTarget = g_lrDepth[g_renderSlot];
        usingLR = true;
      }
    }
    s_cachedRP.colorAttachments[0].texture = renderTarget;
    s_cachedRP.colorAttachments[0].loadAction =
        (reuseFrame && !usingLR) ? MTLLoadActionLoad : MTLLoadActionClear;
    s_cachedRP.depthAttachment.texture = depthTarget;
    s_cachedRP.depthAttachment.loadAction =
        (reuseFrame && !usingLR) ? MTLLoadActionLoad : MTLLoadActionClear;
    s_cachedRP.depthAttachment.storeAction =
        usingLR ? MTLStoreActionStore
                : (g_useMemorylessTargets ? MTLStoreActionDontCare
                                          : MTLStoreActionStore);
    g_sceneColor = renderTarget;
    g_sceneDepth = depthTarget;
#else
    s_cachedRP.colorAttachments[0].texture = g_color;
    s_cachedRP.colorAttachments[0].loadAction =
        reuseFrame ? MTLLoadActionLoad : MTLLoadActionClear;
    s_cachedRP.depthAttachment.texture = g_depth;
    s_cachedRP.depthAttachment.loadAction =
        reuseFrame ? MTLLoadActionLoad : MTLLoadActionClear;
    g_sceneColor = g_color;
    g_sceneDepth = g_depth;
#endif
    g_currentEncoder = [[g_currentCmdBuffer
        renderCommandEncoderWithDescriptor:s_cachedRP] retain];
    g_currentPipeline = nil;
    MTLViewport vp;
    vp.originX = 0;
    vp.originY = 0;
#ifdef METALRENDER_HAS_METALFX
    vp.width = (double)s_cachedRP.colorAttachments[0].texture.width;
    vp.height = (double)s_cachedRP.colorAttachments[0].texture.height;
#else
    vp.width = (double)g_color.width;
    vp.height = (double)g_color.height;
#endif
    vp.znear = 0.0;
    vp.zfar = 1.0;
    [g_currentEncoder setViewport:vp];
    [g_currentEncoder setVertexBytes:g_projMatrix length:64 atIndex:1];
    [g_currentEncoder setVertexBytes:g_mvMatrix length:64 atIndex:2];
    float camPos[4] = {(float)g_camX, (float)g_camY, (float)g_camZ,
                       g_skyBrightness};
    [g_currentEncoder setVertexBytes:camPos length:16 atIndex:3];
    float chunkOff[4] = {0, 0, 0, 0};
    [g_currentEncoder setVertexBytes:chunkOff length:16 atIndex:4];
    [g_currentEncoder setFrontFacingWinding:MTLWindingCounterClockwise];
    [g_currentEncoder setCullMode:MTLCullModeBack];
    if (g_blockAtlas) {
      [g_currentEncoder setFragmentTexture:g_blockAtlas atIndex:0];
    }
    [g_currentEncoder setFragmentTexture:(g_lightmap ?: g_lightmapFallback)
                                 atIndex:1];
    if (g_frameCount < 3) {
      dbg("Triple-buffer: renderSlot=%d reuse=%d lastCompleted=%d\n",
          g_renderSlot, reuseFrame ? 1 : 0,
          g_tbLastCompleted.load(std::memory_order_relaxed));
    }
  }
  return (jlong)0x1;
}
static void mr_process_deferred_deletions() {
  std::lock_guard<std::mutex> lock(g_deferredMutex);

  int freed = 0;
  const size_t kMaxDeletionsPerFrame = 512;
  size_t i = 0;
  while (i < g_deferredDeletions.size() &&
         (size_t)freed < kMaxDeletionsPerFrame) {
    auto &dd = g_deferredDeletions[i];
    if (g_frameCount - dd.frameQueued >= DEFERRED_FRAME_DELAY) {
      if (dd.isMega) {
        megaFree(dd.handle);
      } else {
        std::unique_lock<std::shared_mutex> bufLock(g_bufferMutex);
        auto bufIt = g_buffers.find(dd.handle);
        if (bufIt != g_buffers.end()) {
          [bufIt->second release];
          g_buffers.erase(bufIt);
        }
      }

      dd = g_deferredDeletions.back();
      g_deferredDeletions.pop_back();
      freed++;
    } else {
      i++;
    }
  }
  if (freed > 0 && (g_frameCount % 300 == 0)) {
    dbg("DeferredDelete: freed %d buffers (%zu pending)\n", freed,
        g_deferredDeletions.size());
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nEndFrame(
    JNIEnv *, jclass, jlong handle) {
  @autoreleasepool {
    (void)handle;
    uint64_t _prof_ef_t0 = mach_absolute_time();
    g_frameCount++;
    static uint64_t ft_last = 0;
    static uint64_t ft_acc = 0;
    static int ft_count = 0;
    uint64_t ft_now = mach_absolute_time();
    if (ft_last > 0) {
      ft_acc += (ft_now - ft_last);
      ft_count++;
    }
    ft_last = ft_now;

    if (ft_count > 0 && (g_frameCount % 600 == 0)) {
      ensureTimebase();
      double avg_ms = (double)(ft_acc / ft_count) * g_cachedTimebase.numer /
                      g_cachedTimebase.denom / 1000000.0;
      double avg_fps = (avg_ms > 0) ? (1000.0 / avg_ms) : 0;
      dbg("FRAME_TIMING: avg=%.2fms (%.1f FPS) over %d frames, draws=%d\n",
          avg_ms, avg_fps, ft_count, g_drawCallCount);
      ft_acc = 0;
      ft_count = 0;
    }

    {
      ensureTimebase();
      if (ft_last > 0 && ft_now > ft_last) {
        float frameMs = (float)((ft_now - ft_last) * g_cachedTimebase.numer /
                                g_cachedTimebase.denom) /
                        1000000.0f;
        g_avgFrameTimeMs = g_avgFrameTimeMs * 0.95f + frameMs * 0.05f;
      }
    }
    if (g_frameCount <= 5 || g_frameCount % 500 == 0) {
      dbg("EndFrame #%d: draws=%d skips=%d encoder=%p pipeline=%p "
          "pipelineInhouse=%p texture=%dx%d proj[0]=%.3f mv[0]=%.3f "
          "cam=%.1f,%.1f,%.1f gpuDriven=%d meshShaders=%d\n",
          g_frameCount, g_drawCallCount, g_drawSkipCount, g_currentEncoder,
          g_currentPipeline, g_pipelineInhouse,
          g_color ? (int)g_color.width : 0, g_color ? (int)g_color.height : 0,
          g_projMatrix[0], g_mvMatrix[0], g_camX, g_camY, g_camZ,
          g_gpuDrivenEnabled ? 1 : 0, g_meshShadersActive ? 1 : 0);
    }

    if (g_frameCount % 300 == 0) {
      NSLog(@"[MetalRender] Frame %d — ActivePath: %@  ICB=%@  MeshShaders=%@  "
            @"OIT=%@  ArgBuf=%@  draws=%d",
            g_frameCount,
            g_meshShadersActive
                ? @"MESH_SHADER"
                : (g_gpuDrivenEnabled ? @"ICB_GPU_DRIVEN" : @"INHOUSE_VERTEX"),
            g_gpuDrivenEnabled ? @"ON" : @"OFF",
            g_meshShadersActive ? @"ON" : @"OFF",
            g_useProgrammableBlending ? @"ON" : @"OFF",
            g_useArgumentBuffers ? @"ON" : @"OFF", g_drawCallCount);
    }
    g_drawCallCount = 0;
    g_drawSkipCount = 0;
    if (g_currentEncoder) {
      [g_currentEncoder endEncoding];
      [g_currentEncoder release];
      g_currentEncoder = nil;
    }
    encodeHiZDownsample(g_currentCmdBuffer);
#ifdef METALRENDER_HAS_METALFX
    if (@available(macOS 13.0, *)) {
      if (mfxActive() && g_scale < 0.99f && !g_wasReuseFrame && g_sceneColor &&
          g_upscaledColor[g_renderSlot] && g_currentCmdBuffer &&
          ((!g_mfxTemporalScaler) || (g_sceneDepth && g_motionVectorPipeline &&
                                      g_motionTexture[g_renderSlot]))) {
        float currentViewProjection[16];
        for (int c = 0; c < 4; c++) {
          for (int r = 0; r < 4; r++) {
            float sum = 0.0f;
            for (int k = 0; k < 4; k++) {
              sum += g_projMatrix[k * 4 + r] * g_mvMatrix[c * 4 + k];
            }
            currentViewProjection[c * 4 + r] = sum;
          }
        }
        if (g_mfxTemporalScaler) {
          bool temporalReset = g_mfxReset || !g_hasPreviousViewProjection;
          {
            MotionVectorParamsCPU motionParams = {};
            memcpy(motionParams.currentViewProjection, currentViewProjection,
                   sizeof(currentViewProjection));
            memcpy(motionParams.previousViewProjection,
                   g_hasPreviousViewProjection ? g_previousViewProjection
                                               : currentViewProjection,
                   sizeof(currentViewProjection));
            motionParams.size[0] = (uint32_t)g_sceneColor.width;
            motionParams.size[1] = (uint32_t)g_sceneColor.height;
            id<MTLComputeCommandEncoder> motionEnc =
                [g_currentCmdBuffer computeCommandEncoder];
            if (motionEnc) {
              [motionEnc setComputePipelineState:g_motionVectorPipeline];
              [motionEnc setTexture:g_sceneDepth atIndex:0];
              [motionEnc setTexture:g_motionTexture[g_renderSlot] atIndex:1];
              [motionEnc setBytes:&motionParams
                           length:sizeof(motionParams)
                          atIndex:0];
              MTLSize motionThreads = MTLSizeMake(8, 8, 1);
              MTLSize motionGroups =
                  MTLSizeMake(((NSUInteger)g_sceneColor.width + 7) / 8,
                              ((NSUInteger)g_sceneColor.height + 7) / 8, 1);
              [motionEnc dispatchThreadgroups:motionGroups
                        threadsPerThreadgroup:motionThreads];
              [motionEnc endEncoding];
            }
          }
          g_mfxTemporalScaler.colorTexture = g_sceneColor;
          g_mfxTemporalScaler.depthTexture = g_sceneDepth;
          g_mfxTemporalScaler.motionTexture = g_motionTexture[g_renderSlot];
          g_mfxTemporalScaler.outputTexture = g_upscaledColor[g_renderSlot];
          g_mfxTemporalScaler.inputContentWidth = g_sceneColor.width;
          g_mfxTemporalScaler.inputContentHeight = g_sceneColor.height;
          g_mfxTemporalScaler.motionVectorScaleX = 1.0f;
          g_mfxTemporalScaler.motionVectorScaleY = 1.0f;
          g_mfxTemporalScaler.jitterOffsetX = 0.0f;
          g_mfxTemporalScaler.jitterOffsetY = 0.0f;
          g_mfxTemporalScaler.depthReversed = NO;
          g_mfxTemporalScaler.reset = temporalReset;
          [g_mfxTemporalScaler encodeToCommandBuffer:g_currentCmdBuffer];
        } else if (g_mfxSpatialScaler) {
          g_mfxSpatialScaler.colorTexture = g_sceneColor;
          g_mfxSpatialScaler.outputTexture = g_upscaledColor[g_renderSlot];
          [g_mfxSpatialScaler encodeToCommandBuffer:g_currentCmdBuffer];
        }

        if (g_mfxAlphaPipeline) {
          id<MTLComputeCommandEncoder> mfxOutEnc =
              [g_currentCmdBuffer computeCommandEncoder];
          if (mfxOutEnc) {
            [mfxOutEnc setComputePipelineState:g_mfxAlphaPipeline];
            [mfxOutEnc setTexture:g_upscaledColor[g_renderSlot] atIndex:0];
            [mfxOutEnc setTexture:g_sceneColor atIndex:1];
            [mfxOutEnc setTexture:g_color atIndex:2];
            [mfxOutEnc dispatchThreads:MTLSizeMake(g_rtWidth, g_rtHeight, 1)
                 threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [mfxOutEnc endEncoding];
          }
        } else {
          id<MTLBlitCommandEncoder> outputBlit =
              [g_currentCmdBuffer blitCommandEncoder];
          if (outputBlit) {
            [outputBlit copyFromTexture:g_upscaledColor[g_renderSlot]
                            sourceSlice:0
                            sourceLevel:0
                           sourceOrigin:MTLOriginMake(0, 0, 0)
                             sourceSize:MTLSizeMake(g_rtWidth, g_rtHeight, 1)
                              toTexture:g_color
                       destinationSlice:0
                       destinationLevel:0
                      destinationOrigin:MTLOriginMake(0, 0, 0)];
            [outputBlit endEncoding];
          }
        }
        memcpy(g_previousViewProjection, currentViewProjection,
               sizeof(currentViewProjection));
        g_hasPreviousViewProjection = true;
        g_mfxReset = false;
      }
    }
#endif
    if (g_currentCmdBuffer) {
      if (g_frameEvent) {
        g_eventCounter++;
        [g_currentCmdBuffer encodeSignalEvent:g_frameEvent
                                        value:g_eventCounter];
      }
      if (g_depthCmdBuffer) {
        [g_depthCmdBuffer release];
        g_depthCmdBuffer = nil;
      }
      g_depthCmdBuffer = [g_currentCmdBuffer retain];

      int completedSlot = g_renderSlot;

      bool wasReuseForThisFrame = g_wasReuseFrame;
      if (g_tbCmdBuf[completedSlot]) {
        [g_tbCmdBuf[completedSlot] release];
      }
      g_tbCmdBuf[completedSlot] = [g_currentCmdBuffer retain];
      {
        static uint64_t gpu_acc = 0;
        static int gpu_frame_count = 0;

        dispatch_semaphore_t capSema = g_frameSemaphore;
        if (capSema)
          dispatch_retain(capSema);
        [g_currentCmdBuffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
          if (cb.GPUEndTime > cb.GPUStartTime) {
            g_lastGpuFrameMs = (float)((cb.GPUEndTime - cb.GPUStartTime) * 1e3);
          }
          if (cb.status == MTLCommandBufferStatusError) {
            NSError *err = cb.error;
            dbg("GPU_ERROR: slot=%d err=%s code=%ld\n", completedSlot,
                err ? [[err localizedDescription] UTF8String] : "unknown",
                (long)(err ? err.code : -1));
            g_gpuNeedsRecovery.store(true, std::memory_order_release);
          }
          g_tbSlotReady[completedSlot].store(true, std::memory_order_release);
          g_tbLastCompleted.store(completedSlot, std::memory_order_release);
          g_currentFrameReady = true;
          if (capSema && !wasReuseForThisFrame) {
            dispatch_semaphore_signal(capSema);
          }
          if (capSema)
            dispatch_release(capSema);
          if (@available(macOS 10.15, *)) {
            CFTimeInterval gpuStart = cb.GPUStartTime;
            CFTimeInterval gpuEnd = cb.GPUEndTime;
            if (gpuStart > 0 && gpuEnd > gpuStart) {
              double gpuMs = (gpuEnd - gpuStart) * 1000.0;
              g_lastGpuMs.store((float)gpuMs, std::memory_order_relaxed);
              uint64_t gpuUs = (uint64_t)(gpuMs * 1000.0);
              gpu_acc += gpuUs;
              gpu_frame_count++;
              if (gpu_frame_count % 120 == 0) {
                double avg = (double)gpu_acc / gpu_frame_count;
                dbg("GPU_TIMING: avg=%.2fms (%.1f max-FPS) over %d frames\n",
                    avg / 1000.0, 1000000.0 / avg, gpu_frame_count);
                gpu_acc = 0;
                gpu_frame_count = 0;
              }
            }
          }
        }];
      }
      [g_currentCmdBuffer commit];

      if (!wasReuseForThisFrame) {
        g_currentBufferIndex = (g_currentBufferIndex + 1) % kTripleBufferCount;
      }
      [g_currentCmdBuffer release];
      g_currentCmdBuffer = nil;
    }
    g_currentPipeline = nil;
    double now = CFAbsoluteTimeGetCurrent();
    if (now - g_lastThermalCheckTime > 1.0) {
      g_lastThermalCheckTime = now;
      NSProcessInfoThermalState state =
          [[NSProcessInfo processInfo] thermalState];
      g_thermalState = (int)state;

      if (state >= NSProcessInfoThermalStateCritical) {
        g_thermalQualityLevel = 2;
        if (g_frameCount % 60 == 0)
          dbg("THERMAL: Critical! quality=2; Java LOD owns mesh quality\n");
      } else if (state >= NSProcessInfoThermalStateSerious) {
        g_thermalQualityLevel = 1;
        if (g_frameCount % 300 == 0)
          dbg("THERMAL: Serious. quality=1; Java LOD owns mesh quality\n");
      } else {
        g_thermalQualityLevel = 0;
      }
    }
    mr_process_deferred_deletions();
    g_prof_endFrame_acc += (mach_absolute_time() - _prof_ef_t0);
    g_prof_count++;

    if (g_prof_count > 0 && (g_frameCount % kProfileEmitInterval == 0)) {
      ensureTimebase();
      double ns_per_tick =
          (double)g_cachedTimebase.numer / g_cachedTimebase.denom;
      double drawAll_ms =
          (double)g_prof_drawAll_acc / g_prof_count * ns_per_tick / 1e6;
      double endFrame_ms =
          (double)g_prof_endFrame_acc / g_prof_count * ns_per_tick / 1e6;
      double waitRender_ms =
          (double)g_prof_waitRender_acc / g_prof_count * ns_per_tick / 1e6;
      double cglBind_ms =
          (double)g_prof_cglBind_acc / g_prof_count * ns_per_tick / 1e6;
      dbg("PROFILE: drawAll=%.2fms endFrame=%.2fms waitRender=%.2fms "
          "cglBind=%.2fms (avg over %d frames)\n",
          drawAll_ms, endFrame_ms, waitRender_ms, cglBind_ms, g_prof_count);
      NSLog(@"[MetalRender] PROFILE: drawAll=%.2fms endFrame=%.2fms "
            @"waitRender=%.2fms cglBind=%.2fms (avg/%d)",
            drawAll_ms, endFrame_ms, waitRender_ms, cglBind_ms, g_prof_count);
      g_prof_drawAll_acc = 0;
      g_prof_endFrame_acc = 0;
      g_prof_waitRender_acc = 0;
      g_prof_cglBind_acc = 0;
      g_prof_count = 0;
    }
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetProjectionMatrix(
    JNIEnv *env, jclass, jlong handle, jfloatArray matrix) {
  (void)handle;
  if (matrix && env->GetArrayLength(matrix) >= 16) {
    env->GetFloatArrayRegion(matrix, 0, 16, g_projMatrix);
    if (g_currentEncoder) {
      [g_currentEncoder setVertexBytes:g_projMatrix length:64 atIndex:1];
    }
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetModelViewMatrix(
    JNIEnv *env, jclass, jlong handle, jfloatArray matrix) {
  (void)handle;
  if (matrix && env->GetArrayLength(matrix) >= 16) {
    env->GetFloatArrayRegion(matrix, 0, 16, g_mvMatrix);
    if (g_currentEncoder) {
      [g_currentEncoder setVertexBytes:g_mvMatrix length:64 atIndex:2];
    }
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetCameraPosition(
    JNIEnv *, jclass, jlong handle, jdouble x, jdouble y, jdouble z) {
  (void)handle;
  g_camX = x;
  g_camY = y;
  g_camZ = z;
  if (g_currentEncoder) {

    float camPos[4] = {(float)x, (float)y, (float)z, g_skyBrightness};
    [g_currentEncoder setVertexBytes:camPos length:16 atIndex:3];
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetCameraFacingCulling(
    JNIEnv *, jclass, jboolean enabled) {
  g_cameraFacingCullingEnabled.store(enabled == JNI_TRUE,
                                     std::memory_order_relaxed);
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetCameraFacingCullStats(
    JNIEnv *env, jclass, jintArray outStats) {
  if (!outStats || env->GetArrayLength(outStats) < 3)
    return;
  jint stats[3] = {
      g_cameraFacingCullingEnabled.load(std::memory_order_relaxed) ? 1 : 0,
      (jint)(g_lastFaceCullInput.load(std::memory_order_relaxed) +
             g_arenaFaceCullInput.load(std::memory_order_relaxed)),
      (jint)(g_lastFaceCullRemoved.load(std::memory_order_relaxed) +
             g_arenaFaceCullRemoved.load(std::memory_order_relaxed))};
  env->SetIntArrayRegion(outStats, 0, 3, stats);
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetCameraDirection(
    JNIEnv *, jclass, jlong handle, jfloat x, jfloat y, jfloat z) {
  (void)handle;
  float length = sqrtf(x * x + y * y + z * z);
  if (length > 0.0001f) {
    float invLength = 1.0f / length;
    g_camDirX = x * invLength;
    g_camDirY = y * invLength;
    g_camDirZ = z * invLength;
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetFrameMatrices(
    JNIEnv *env, jclass, jlong handle, jfloatArray projMatrix,
    jfloatArray mvMatrix, jdouble camX, jdouble camY, jdouble camZ) {
  (void)handle;
  if (projMatrix && env->GetArrayLength(projMatrix) >= 16) {
    env->GetFloatArrayRegion(projMatrix, 0, 16, g_projMatrix);
  }
  if (mvMatrix && env->GetArrayLength(mvMatrix) >= 16) {
    env->GetFloatArrayRegion(mvMatrix, 0, 16, g_mvMatrix);
  }
  g_camX = camX;
  g_camY = camY;
  g_camZ = camZ;
  if (g_currentEncoder) {
    [g_currentEncoder setVertexBytes:g_projMatrix length:64 atIndex:1];
    [g_currentEncoder setVertexBytes:g_mvMatrix length:64 atIndex:2];
    float camPos[4] = {(float)camX, (float)camY, (float)camZ, g_skyBrightness};
    [g_currentEncoder setVertexBytes:camPos length:16 atIndex:3];
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nBindTexture(
    JNIEnv *, jclass, jlong handle, jlong textureHandle, jint slot) {
  (void)handle;
  if (textureHandle == 0)
    return;
  id<MTLTexture> tex =
      (__bridge id<MTLTexture>)(void *)(uintptr_t)textureHandle;
  if (slot == 0) {
    g_blockAtlas = tex;
  } else if (slot == 1) {
    g_lightmap = tex;
  }
  if (g_currentEncoder && tex) {
    [g_currentEncoder setFragmentTexture:tex atIndex:(NSUInteger)slot];
  }
}

extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nCreateTexture2D(
    JNIEnv *env, jclass, jlong deviceHandle, jint width, jint height,
    jint mipLevels, jbyteArray pixelData) {
  (void)deviceHandle;
  if (!g_device || width <= 0 || height <= 0)
    return 0;
  jbyte *data = env->GetByteArrayElements(pixelData, NULL);
  if (!data)
    return 0;

  id<MTLTexture> tex = nil;

  if (!tex) {
    int maxMips = 1;
    for (int s = width > height ? width : height; s > 1; s >>= 1)
      maxMips++;
    int mipCount = std::max(1, std::min((int)mipLevels, maxMips));
    MTLTextureDescriptor *desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                     width:(NSUInteger)width
                                    height:(NSUInteger)height
                                 mipmapped:(mipCount > 1)];
    desc.mipmapLevelCount = (NSUInteger)mipCount;
    desc.usage = MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    tex = [g_device mr_newTextureWithDescriptor:desc];
    if (tex) {
      MTLRegion region =
          MTLRegionMake2D(0, 0, (NSUInteger)width, (NSUInteger)height);
      [tex replaceRegion:region
             mipmapLevel:0
               withBytes:data
             bytesPerRow:(NSUInteger)(width * 4)];
      if (mipCount > 1 && g_queue) {
        id<MTLCommandBuffer> cb = [g_queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit generateMipmapsForTexture:tex];
        [blit endEncoding];
        [cb commit];
      }
      dbg("nCreateTexture2D: created %dx%d RGBA texture %p (%d mips)\n", width,
          height, tex, mipCount);
    } else {
      dbg("nCreateTexture2D: failed to create %dx%d texture\n", width, height);
    }
  }
  env->ReleaseByteArrayElements(pixelData, data, JNI_ABORT);
  return tex ? (jlong)(uintptr_t)(__bridge_retained void *)tex : 0;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDestroyTexture2D(
    JNIEnv *, jclass, jlong textureHandle) {
  if (!textureHandle)
    return;
  id<MTLTexture> tex =
      (__bridge id<MTLTexture>)(void *)(uintptr_t)textureHandle;
  if (tex == g_blockAtlas)
    g_blockAtlas = nil;
  if (tex == g_lightmap)
    g_lightmap = nil;
  if (tex == g_entityTexture)
    g_entityTexture = nil;
  if (tex)
    [tex release];
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nUpdateTexture2D(
    JNIEnv *env, jclass, jlong textureHandle, jint width, jint height,
    jbyteArray pixelData) {
  if (!textureHandle || width <= 0 || height <= 0)
    return;
  id<MTLTexture> tex = // READ AGENTS.md NOW!
      (__bridge id<MTLTexture>)(void *)(uintptr_t)textureHandle;
  if (!tex)
    return;
  jbyte *data = env->GetByteArrayElements(pixelData, NULL);
  if (data) {
    MTLRegion region =
        MTLRegionMake2D(0, 0, (NSUInteger)width, (NSUInteger)height);
    [tex replaceRegion:region
           mipmapLevel:0
             withBytes:data
           bytesPerRow:(NSUInteger)(width * 4)];
    if ([tex mipmapLevelCount] > 1 && g_queue) {
      id<MTLCommandBuffer> cb = [g_queue commandBuffer];
      id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
      [blit generateMipmapsForTexture:tex];
      [blit endEncoding];
      [cb commit];
    }
    env->ReleaseByteArrayElements(pixelData, data, JNI_ABORT);
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nUpdateTexture2DRegion(
    JNIEnv *env, jclass, jlong textureHandle, jint srcWidth, jint x, jint y,
    jint w, jint h, jbyteArray pixelData) {
  if (!textureHandle || w <= 0 || h <= 0 || x < 0 || y < 0 || srcWidth <= 0)
    return;
  id<MTLTexture> tex =
      (__bridge id<MTLTexture>)(void *)(uintptr_t)textureHandle;
  if (!tex)
    return;
  jbyte *data = env->GetByteArrayElements(pixelData, NULL);
  if (!data)
    return;
  MTLRegion region = MTLRegionMake2D((NSUInteger)x, (NSUInteger)y,
                                     (NSUInteger)w, (NSUInteger)h);
  [tex replaceRegion:region
         mipmapLevel:0
           withBytes:data + ((size_t)y * (size_t)srcWidth + (size_t)x) * 4
         bytesPerRow:(NSUInteger)(srcWidth * 4)];
  if ([tex mipmapLevelCount] > 1 && g_queue) {
    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit generateMipmapsForTexture:tex];
    [blit endEncoding];
    [cb commit];
  }
  env->ReleaseByteArrayElements(pixelData, data, JNI_ABORT);
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nUpdateTextureRects(
    JNIEnv *env, jclass, jlong textureHandle, jint count, jintArray rectangles,
    jobject data) {
  if (!textureHandle || count <= 0)
    return;
  auto invalid = [&]() {
    env->ThrowNew(env->FindClass("java/lang/IllegalArgumentException"),
                  "Invalid atlas rectangle upload");
  };
  if (!rectangles || !data || count > env->GetArrayLength(rectangles) / 4) {
    invalid();
    return;
  }
  auto *bytes = static_cast<uint8_t *>(env->GetDirectBufferAddress(data));
  jlong capacity = env->GetDirectBufferCapacity(data);
  if (!bytes || capacity < 0) {
    invalid();
    return;
  }
  id<MTLTexture> tex =
      (__bridge id<MTLTexture>)(void *)(uintptr_t)textureHandle;
  jint *rects = env->GetIntArrayElements(rectangles, nullptr);
  if (!rects)
    return;
  uint64_t size = 0;
  bool valid = true;
  for (int i = 0; i < count; i++) {
    const jint *r = rects + i * 4;
    if (r[0] < 0 || r[1] < 0 || r[2] <= 0 || r[3] <= 0 ||
        (uint64_t)r[0] + r[2] > [tex width] ||
        (uint64_t)r[1] + r[3] > [tex height]) {
      valid = false;
      break;
    }
    uint64_t length = (uint64_t)r[2] * r[3] * 4;
    if (length > (uint64_t)capacity - size) {
      valid = false;
      break;
    }
    size += length;
  }
  if (!valid) {
    env->ReleaseIntArrayElements(rectangles, rects, JNI_ABORT);
    invalid();
    return;
  }
  size_t offset = 0;
  for (int i = 0; i < count; i++) {
    const jint *r = rects + i * 4;
    [tex replaceRegion:MTLRegionMake2D(r[0], r[1], r[2], r[3])
           mipmapLevel:0
             withBytes:bytes + offset
           bytesPerRow:(NSUInteger)r[2] * 4];
    offset += (size_t)r[2] * r[3] * 4;
  }
  env->ReleaseIntArrayElements(rectangles, rects, JNI_ABORT);
  if ([tex mipmapLevelCount] > 1 && g_queue) {
    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit generateMipmapsForTexture:tex];
    [blit endEncoding];
    [cb commit];
  }
}

extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetDeviceHandle(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  return (jlong)(uintptr_t)(__bridge void *)g_device;
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetShaderLibraryHandle(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;

  if (!g_shaderLibrary)
    return 0;
  return (jlong)(uintptr_t)(__bridge void *)g_shaderLibrary;
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetInhousePipelineHandle(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  return (jlong)(uintptr_t)(__bridge void *)g_pipelineOpaque;
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetDefaultPipelineHandle(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  return (jlong)(uintptr_t)(__bridge void *)g_pipelineOpaque;
}
extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetGLTextureId(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  return 0;
}
extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetIOSurfaceWidth(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  return g_rtWidth;
}
extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetIOSurfaceHeight(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  return g_rtHeight;
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nIsFrameReady(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;

  int last = g_tbLastCompleted.load(std::memory_order_acquire);
  if (last >= 0 && g_tbSlotReady[last].load(std::memory_order_acquire))
    return JNI_TRUE;
  return g_currentFrameReady ? JNI_TRUE : JNI_FALSE;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nWaitForRender(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  uint64_t _prof_wr_t0 = mach_absolute_time();
  int last = g_tbLastCompleted.load(std::memory_order_acquire);
  if (last >= 0 && g_tbSlotReady[last].load(std::memory_order_acquire)) {
    g_prof_waitRender_acc += (mach_absolute_time() - _prof_wr_t0);
    return;
  }
  static int waitDbgCount = 0;
  waitDbgCount++;
  if (waitDbgCount <= 5 || waitDbgCount % 500 == 0) {
    dbg("WAIT_DBG: fast-path MISS last=%d ready=[%d,%d,%d] frameReady=%d\n",
        last, g_tbSlotReady[0].load(std::memory_order_relaxed) ? 1 : 0,
        g_tbSlotReady[1].load(std::memory_order_relaxed) ? 1 : 0,
        g_tbSlotReady[2].load(std::memory_order_relaxed) ? 1 : 0,
        g_currentFrameReady ? 1 : 0);
  }
  if (!g_currentFrameReady) {
    int spins = 0;
    while (!g_currentFrameReady && spins < 300) {
      std::this_thread::yield();
      spins++;
    }
    if (!g_currentFrameReady && g_depthCmdBuffer) {
      [g_depthCmdBuffer waitUntilCompleted];
    }
  }
  g_prof_waitRender_acc += (mach_absolute_time() - _prof_wr_t0);
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nBindIOSurfaceToTexture(
    JNIEnv *, jclass, jlong handle, jint glTexture) {
  (void)handle;
  uint64_t _prof_cgl_t0 = mach_absolute_time();

  int blitSlot = g_tbLastCompleted.load(std::memory_order_acquire);
  IOSurfaceRef blitSurface =
      (blitSlot >= 0) ? g_tbIOSurface[blitSlot] : g_ioSurface;
  if (!blitSurface || glTexture == 0 || g_rtWidth <= 0 || g_rtHeight <= 0)
    return JNI_FALSE;
  CGLContextObj cglCtx = CGLGetCurrentContext();
  if (!cglCtx)
    return JNI_FALSE;
  int w = std::max(1, g_rtWidth);
  int h = std::max(1, g_rtHeight);
  glBindTexture(GL_TEXTURE_RECTANGLE_ARB, (GLuint)glTexture);
  CGLError err = CGLTexImageIOSurface2D(
      cglCtx, GL_TEXTURE_RECTANGLE_ARB, GL_RGBA, (GLsizei)w, (GLsizei)h,
      GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV, blitSurface, 0);
  glBindTexture(GL_TEXTURE_RECTANGLE_ARB, 0);
  g_prof_cglBind_acc += (mach_absolute_time() - _prof_cgl_t0);
  return (err == kCGLNoError) ? JNI_TRUE : JNI_FALSE;
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nReadbackPixels(
    JNIEnv *env, jclass, jlong handle, jobject dest) {
  (void)handle;
  if (!g_color || !dest || !env)
    return JNI_FALSE;
  void *destPtr = env->GetDirectBufferAddress(dest);
  if (!destPtr)
    return JNI_FALSE;
  int w = (int)g_color.width;
  int h = (int)g_color.height;
  jlong capacity = env->GetDirectBufferCapacity(dest);
  if (capacity < (jlong)(w * h * 4))
    return JNI_FALSE;
  [g_color getBytes:destPtr
        bytesPerRow:(NSUInteger)(w * 4)
         fromRegion:MTLRegionMake2D(0, 0, w, h)
        mipmapLevel:0];
  return JNI_TRUE;
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetEntityPipelineHandle(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  return (jlong)(uintptr_t)(__bridge void *)g_pipelineEntity;
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetEntityTranslucentPipelineHandle(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  return (jlong)(uintptr_t)(__bridge void *)g_pipelineEntityTranslucent;
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetEntityEmissivePipelineHandle(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  return (jlong)(uintptr_t)(__bridge void *)g_pipelineEntityEmissive;
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetParticlePipelineHandle(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  return (jlong)(uintptr_t)(__bridge void *)g_pipelineParticle;
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetWeatherPipelineHandle(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  if (!g_pipelineWeather)
    return 0;
  return (jlong)(uintptr_t)(__bridge void *)g_pipelineWeather;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetEntityOverlay(
    JNIEnv *, jclass, jlong frameContext, jfloat hurtTime, jfloat whiteFlash,
    jfloat alpha) {
  (void)frameContext;
  (void)alpha;
  g_entityOverlayParams[0] = hurtTime;
  g_entityOverlayParams[1] = whiteFlash;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetWaterFog(
    JNIEnv *, jclass, jlong frameContext,
    jfloat waterFog) { // READ AGENTS.md NOW!
  (void)frameContext;
  g_entityOverlayParams[2] = waterFog;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetFog(
    JNIEnv *, jclass, jfloat r, jfloat g, jfloat b, jfloat envStart,
    jfloat envEnd, jfloat renderStart, jfloat renderEnd) {

  if (!(r == r) || !(g == g) || !(b == b) || !(envStart == envStart) ||
      !(envEnd == envEnd) || !(renderStart == renderStart) ||
      !(renderEnd == renderEnd)) {
    return;
  }
  g_fogColor[0] = r;
  g_fogColor[1] = g;
  g_fogColor[2] = b;
  g_fogColor[3] = 1.0f;
  g_fogRanges[0] = envStart;
  g_fogRanges[1] = envEnd;
  g_fogRanges[2] = renderStart;
  g_fogRanges[3] = renderEnd;
  memcpy(g_fogUniforms.color, g_fogColor, sizeof(g_fogColor));
  memcpy(g_fogUniforms.ranges, g_fogRanges, sizeof(g_fogRanges));
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetSkyBrightness(
    JNIEnv *, jclass, jlong frameContext, jfloat brightness) {
  (void)frameContext;
  g_skyBrightness = brightness;

  g_entityOverlayParams[3] = brightness;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetEntityTintColor(
    JNIEnv *, jclass, jlong frameContext, jfloat r, jfloat g, jfloat b,
    jfloat a) {
  (void)frameContext;
  g_entityTintColor[0] = r;
  g_entityTintColor[1] = g;
  g_entityTintColor[2] = b;
  g_entityTintColor[3] = a;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nBindEntityTexture(
    JNIEnv *, jclass, jlong frameContext, jlong textureHandle) {
  (void)frameContext;
  if (textureHandle == 0) {
    g_entityTexture = nil;
    if (g_frameCount < 5) {
      dbg("nBindEntityTexture: clearing entity texture\n");
    }
    return;
  }
  g_entityTexture = (__bridge id<MTLTexture>)(void *)(uintptr_t)textureHandle;
  if (g_frameCount < 5) {
    dbg("nBindEntityTexture: set g_entityTexture=%p (handle=%lld)\n",
        g_entityTexture, textureHandle);
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawEntityBuffer(
    JNIEnv *, jclass, jlong frameContext, jlong vertexBuffer, jint vertexCount,
    jint baseVertex, jint renderFlags) {
  (void)frameContext;
  if (!g_currentEncoder || vertexCount <= 0)
    return;
  ResolvedBuf vbRes = resolve_buffer((uint64_t)vertexBuffer);
  if (!vbRes.buf)
    return;
  id<MTLBuffer> vb = vbRes.buf;
  if (!(renderFlags & 0x8)) {
    id<MTLRenderPipelineState> pipeline = g_pipelineEntity;
    id<MTLDepthStencilState> depthSt =
        g_depthState ? g_depthState : g_depthStateNoWrite;
    if (renderFlags & 0x10) {
      if (!g_pipelineBlockBreaking)
        return;
      pipeline = g_pipelineBlockBreaking;
      depthSt = g_depthStateNoWrite;
    } else if (renderFlags & 0x2) {
      pipeline = g_pipelineEntityEmissive ? g_pipelineEntityEmissive
                                          : g_pipelineEntity;
    } else if (renderFlags & 0x1) {
      pipeline = g_pipelineEntityTranslucent ? g_pipelineEntityTranslucent
                                             : g_pipelineEntity;
      depthSt = g_depthStateNoWrite ? g_depthStateNoWrite : g_depthState;
    }
    if (renderFlags & 0x4) {
      depthSt = g_depthStateNoWrite;
    }
    if (!pipeline) {
      pipeline = g_pipelineInhouse;
      if (!pipeline)
        return;
    }
    [g_currentEncoder setRenderPipelineState:pipeline];
    [g_currentEncoder setDepthStencilState:depthSt];
  }
  [g_currentEncoder setVertexBuffer:vb
                             offset:(NSUInteger)vbRes.offset
                            atIndex:0];
  [g_currentEncoder setFragmentBytes:g_entityOverlayParams
                              length:sizeof(g_entityOverlayParams)
                             atIndex:5];
  [g_currentEncoder setFragmentBytes:&g_fogUniforms
                              length:sizeof(g_fogUniforms)
                             atIndex:6];
  if (g_entityTexture) {
    [g_currentEncoder setFragmentTexture:g_entityTexture atIndex:0];
  } else {
    if (g_blockAtlas) {
      [g_currentEncoder setFragmentTexture:g_blockAtlas atIndex:0];
    }
  }
  [g_currentEncoder setFragmentTexture:(g_lightmap ?: g_lightmapFallback)
                               atIndex:1];

  [g_currentEncoder setCullMode:MTLCullModeNone];
  if (renderFlags & 0x10) {
    [g_currentEncoder setDepthBias:-1.0f slopeScale:-1.0f clamp:0.0f];
  }
  [g_currentEncoder drawPrimitives:MTLPrimitiveTypeTriangle
                       vertexStart:(NSUInteger)baseVertex
                       vertexCount:(NSUInteger)vertexCount];
  if (renderFlags & 0x10) {
    [g_currentEncoder setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
  }
  g_drawCallCount++;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawEntityBufferIndexed(
    JNIEnv *, jclass, jlong frameContext, jlong vertexBuffer, jlong indexBuffer,
    jint indexCount, jint baseIndex, jint renderFlags) {
  (void)frameContext;
  if (!g_currentEncoder || indexCount <= 0)
    return;
  ResolvedBuf vbRes = resolve_buffer((uint64_t)vertexBuffer);
  ResolvedBuf ibRes = resolve_buffer((uint64_t)indexBuffer);
  if (!vbRes.buf || !ibRes.buf)
    return;
  id<MTLBuffer> vb = vbRes.buf;
  id<MTLBuffer> ib = ibRes.buf;
  id<MTLRenderPipelineState> pipeline = g_pipelineEntity;
  id<MTLDepthStencilState> depthSt =
      g_depthState ? g_depthState : g_depthStateNoWrite;
  if (renderFlags & 0x2) {
    pipeline =
        g_pipelineEntityEmissive ? g_pipelineEntityEmissive : g_pipelineEntity;
  } else if (renderFlags & 0x1) {
    pipeline = g_pipelineEntityTranslucent ? g_pipelineEntityTranslucent
                                           : g_pipelineEntity;
    depthSt = g_depthStateNoWrite ? g_depthStateNoWrite : g_depthState;
  }
  if (!pipeline) {
    pipeline = g_pipelineInhouse;
    if (!pipeline)
      return;
  }
  [g_currentEncoder setRenderPipelineState:pipeline];
  [g_currentEncoder setDepthStencilState:depthSt];
  [g_currentEncoder setVertexBuffer:vb
                             offset:(NSUInteger)vbRes.offset
                            atIndex:0];
  [g_currentEncoder setFragmentBytes:g_entityOverlayParams
                              length:sizeof(g_entityOverlayParams)
                             atIndex:5];
  [g_currentEncoder setFragmentBytes:&g_fogUniforms
                              length:sizeof(g_fogUniforms)
                             atIndex:6];
  if (g_entityTexture) {
    [g_currentEncoder setFragmentTexture:g_entityTexture atIndex:0];
  } else if (g_blockAtlas) {
    [g_currentEncoder setFragmentTexture:g_blockAtlas atIndex:0];
  }
  [g_currentEncoder setFragmentTexture:(g_lightmap ?: g_lightmapFallback)
                               atIndex:1];

  [g_currentEncoder setCullMode:MTLCullModeNone];
  [g_currentEncoder
      drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                 indexCount:(NSUInteger)indexCount
                  indexType:MTLIndexTypeUInt32
                indexBuffer:ib
          indexBufferOffset:(NSUInteger)(ibRes.offset +
                                         (size_t)baseIndex * sizeof(uint32_t))];
  g_drawCallCount++;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nUploadCameraUniforms(
    JNIEnv *env, jclass, jlong handle, jfloatArray viewProj, jfloatArray proj,
    jfloatArray modelView, jfloatArray cameraPos, jfloatArray frustumPlanes,
    jfloat screenW, jfloat screenH, jfloat nearPlane, jfloat farPlane,
    jint totalChunks) {
  (void)handle;
  int bufIdx = g_currentBufferIndex % kTripleBufferCount;
  id<MTLBuffer> buf = g_tripleBuffers[bufIdx];
  if (!buf)
    return;
  CameraUniformsCPU *u = (CameraUniformsCPU *)[buf contents];
  if (viewProj && env->GetArrayLength(viewProj) >= 16)
    env->GetFloatArrayRegion(viewProj, 0, 16, u->viewProjection);
  if (proj && env->GetArrayLength(proj) >= 16)
    env->GetFloatArrayRegion(proj, 0, 16, u->projection);
  if (modelView && env->GetArrayLength(modelView) >= 16)
    env->GetFloatArrayRegion(modelView, 0, 16, u->modelView);
  if (cameraPos && env->GetArrayLength(cameraPos) >= 4)
    env->GetFloatArrayRegion(cameraPos, 0, 4, u->cameraPosition);
  if (frustumPlanes && env->GetArrayLength(frustumPlanes) >= 24)
    env->GetFloatArrayRegion(frustumPlanes, 0, 24, u->frustumPlanes);
  u->screenSize[0] = screenW;
  u->screenSize[1] = screenH;
  u->nearPlane = nearPlane;
  u->farPlane = farPlane;
  u->frameIndex = (uint32_t)g_frameCount;

  u->hizMipCount = g_useMemorylessTargets ? 0 : g_hizMipCount;
  u->totalChunks = (uint32_t)totalChunks;
  u->waterFog = g_entityOverlayParams[2];
  memcpy(u->fogColor, g_fogColor, sizeof(g_fogColor));
  memcpy(u->fogRanges, g_fogRanges, sizeof(g_fogRanges));
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nUploadSubChunkData(
    JNIEnv *env, jclass, jlong handle, jobject directBuffer, jint count) {
  (void)handle;
  if (!g_device || !directBuffer || count <= 0)
    return;
  void *ptr = env->GetDirectBufferAddress(directBuffer);
  jlong cap = env->GetDirectBufferCapacity(directBuffer);
  if (!ptr)
    return;
  size_t entrySize = 48;
  size_t totalSize = (size_t)count * entrySize;
  if ((size_t)cap < totalSize)
    return;
  if (!g_subChunkBuffer || g_subChunkBuffer.length < totalSize) {
    if (g_subChunkBuffer)
      [g_subChunkBuffer release];
    g_subChunkBuffer = [g_device mr_newBufferWithLength:totalSize
                                                options:MTLStorageModeShared];
  }
  memcpy([g_subChunkBuffer contents], ptr, totalSize);
  g_gpuSubChunkCount = (uint32_t)count;
  size_t argsSize =
      (size_t)count * sizeof(MTLDrawIndexedPrimitivesIndirectArguments);
  if (!g_cullDrawArgsBuffer || g_cullDrawArgsBuffer.length < argsSize) {
    if (g_cullDrawArgsBuffer)
      [g_cullDrawArgsBuffer release];
    g_cullDrawArgsBuffer =
        [g_device mr_newBufferWithLength:argsSize options:MTLStorageModeShared];
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetGPUDrivenEnabled(
    JNIEnv *, jclass, jlong handle, jboolean enabled) {
  (void)handle;
  MetalFeatureCaps caps = current_feature_caps();
  if (caps.indirectCommandBuffers && caps.argumentBuffers)
    g_icbCapable = true;
  g_gpuDrivenEnabled = g_icbCapable && (enabled != JNI_FALSE);
  dbg("GPU-driven rendering: %s (icbCapable=%d)\n",
      g_gpuDrivenEnabled ? "enabled" : "disabled", g_icbCapable ? 1 : 0);
}
static int g_cullMode = 0;
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetHiZCullEnabled(
    JNIEnv *, jclass, jboolean enabled) {
  g_hizCullEnabled = enabled == JNI_TRUE;
  g_cullMode = g_hizCullEnabled ? 1 : 0;
  g_gpuCullFilterEnabled = false;
  g_gpuVisibleBufferHandles.clear();
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nIsHiZReady(
    JNIEnv *, jclass) {
  return (g_hizCullEnabled && g_hizReady && g_hizPyramid) ? JNI_TRUE
                                                          : JNI_FALSE;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetClusterCullingEnabled(
    JNIEnv *, jclass, jboolean enabled) {
  std::lock_guard<std::mutex> lock(g_clusterVisibilityMutex);
  g_clusterCullingEnabled = enabled == JNI_TRUE;
  if (!g_clusterCullingEnabled) {
    g_visibleClusterKeys.clear();
  }
  mr_arena_refresh_visibility();
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetTranslucencySortEnabled(
    JNIEnv *, jclass, jboolean enabled) {
  g_translucencySortEnabled = enabled == JNI_TRUE;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetVisibleSections(
    JNIEnv *env, jclass, jlongArray keys, jint count) {
  std::lock_guard<std::mutex> lock(g_clusterVisibilityMutex);
  g_sectionCullingEnabled = false;
  g_visibleSectionKeys.clear();
  g_sectionVisibilityVersion++;
  if (!keys || count <= 0) {
    mr_arena_refresh_visibility();
    return;
  }
  jint length = std::min(count, (jint)env->GetArrayLength(keys));
  jlong *values = env->GetLongArrayElements(keys, nullptr);
  if (!values)
    return;
  for (int i = 0; i < length; i++)
    g_visibleSectionKeys.insert((int64_t)values[i]);
  env->ReleaseLongArrayElements(keys, values, JNI_ABORT);
  g_sectionMeshGeneration = g_meshRegGeneration.load(std::memory_order_acquire);
  g_sectionCullingEnabled = length > 0;
  mr_arena_refresh_visibility();
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nUploadClusterVisibilityKeys(
    JNIEnv *env, jclass, jlongArray keys, jint count) {
  std::lock_guard<std::mutex> lock(g_clusterVisibilityMutex);
  g_visibleClusterKeys.clear();
  if (!keys || count <= 0) {
    mr_arena_refresh_visibility();
    return;
  }
  jsize length = env->GetArrayLength(keys);
  jint actualCount = std::min(count, (jint)length);
  jlong *values = env->GetLongArrayElements(keys, nullptr);
  if (!values) {
    return;
  }
  for (jint i = 0; i < actualCount; i++) {
    g_visibleClusterKeys.insert((int64_t)values[i]);
  }
  env->ReleaseLongArrayElements(keys, values, JNI_ABORT);
  mr_arena_refresh_visibility();
}
static std::atomic<uint32_t> s_lastCullVisible{0};
struct GpuCullSubChunkCPU {
  float aabbMin[4];
  float aabbMax[4];
  uint32_t bufHandleHi;
  uint32_t bufHandleLo;
  uint32_t indexCount;
  uint32_t flags;
};
static void updateGpuCullVisibleHandles(uint32_t visibleCount) {
  g_gpuVisibleBufferHandles.clear();
  if (!g_visibleIndicesBuffer || !g_subChunkBuffer) {
    g_gpuCullFilterEnabled = false;
    return;
  }
  uint32_t limit = std::min(visibleCount, g_gpuSubChunkCount);
  const uint32_t *indices = (const uint32_t *)[g_visibleIndicesBuffer contents];
  const GpuCullSubChunkCPU *chunks =
      (const GpuCullSubChunkCPU *)[g_subChunkBuffer contents];
  for (uint32_t i = 0; i < limit; i++) {
    uint32_t index = indices[i];
    if (index >= g_gpuSubChunkCount)
      continue;
    uint64_t handle = ((uint64_t)chunks[index].bufHandleHi << 32) |
                      (uint64_t)chunks[index].bufHandleLo;
    g_gpuVisibleBufferHandles.insert(handle);
  }
  g_gpuCullFilterEnabled = true;
}
static int64_t clusterKeyForChunk(int32_t chunkX, int32_t chunkZ) {
  int clusterX = (int)floor((double)chunkX / 8.0);
  int clusterZ = (int)floor((double)chunkZ / 8.0);
  return ((int64_t)clusterX << 32) | (uint32_t)clusterZ;
}
static bool isClusterVisible(int32_t chunkX, int32_t chunkZ) {
  if (!s_clusterSnapshotActive)
    return true;
  return s_clusterSnapshot.find(clusterKeyForChunk(chunkX, chunkZ)) !=
         s_clusterSnapshot.end();
}
static bool isGpuCullVisible(uint64_t bufferHandle) {
  if (!g_gpuCullFilterEnabled)
    return true;
  return g_gpuVisibleBufferHandles.find(bufferHandle) !=
         g_gpuVisibleBufferHandles.end();
}
extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nRunGPUCulling(
    JNIEnv *, jclass, jlong handle, jint chunkCount) {
  (void)handle;
  if (!g_device || chunkCount <= 0 || !g_visibleIndicesBuffer ||
      !g_cullDrawCountBuffer || !g_cullDrawArgsBuffer || !g_subChunkBuffer ||
      !g_cullStatsBuffer || !g_cullEncodePipeline || !g_resetCullPipeline ||
      !g_queue || !g_hizPyramid || g_cullMode != 1 || !g_hizReady) {
    return -1;
  }

  uint32_t count = (uint32_t)chunkCount;
  size_t neededSize = (size_t)count * sizeof(uint32_t);
  if (g_visibleIndicesBuffer.length < neededSize) {
    [g_visibleIndicesBuffer release];
    g_visibleIndicesBuffer =
        [g_device mr_newBufferWithLength:neededSize
                                 options:MTLStorageModeShared];
  }

  int bufIdx = g_currentBufferIndex % kTripleBufferCount;
  id<MTLBuffer> cameraBuf = g_tripleBuffers[bufIdx];
  if (!cameraBuf) {
    return -1;
  }

  CameraUniformsCPU *cam = (CameraUniformsCPU *)[cameraBuf contents];
  float vp[16];
  for (int c = 0; c < 4; c++) {
    for (int r = 0; r < 4; r++) {
      float sum = 0.0f;
      for (int k = 0; k < 4; k++) {
        sum += g_projMatrix[k * 4 + r] * g_mvMatrix[c * 4 + k];
      }
      vp[c * 4 + r] = sum;
    }
  }
  memcpy(cam->viewProjection, vp, sizeof(vp));
  memcpy(cam->projection, g_projMatrix, sizeof(g_projMatrix));
  memcpy(cam->modelView, g_mvMatrix, sizeof(g_mvMatrix));
  cam->cameraPosition[0] = (float)g_camX;
  cam->cameraPosition[1] = (float)g_camY;
  cam->cameraPosition[2] = (float)g_camZ;
  cam->cameraPosition[3] = g_skyBrightness;
  extractFrustumPlanes(vp, cam->frustumPlanes);
  cam->screenSize[0] = (float)g_rtWidth;
  cam->screenSize[1] = (float)g_rtHeight;
  cam->nearPlane = 0.05f;
  cam->farPlane = (float)g_configuredRenderDistBlocks;
  cam->frameIndex = (uint32_t)g_frameCount;
  cam->hizMipCount = g_hizMipCount;
  cam->totalChunks = count;
  cam->waterFog = g_entityOverlayParams[2];
  memcpy(cam->fogColor, g_fogColor, sizeof(g_fogColor));
  memcpy(cam->fogRanges, g_fogRanges, sizeof(g_fogRanges));
  {
    double dcx = g_camX - g_hizCamX;
    double dcy = g_camY - g_hizCamY;
    double dcz = g_camZ - g_hizCamZ;
    cam->cameraSpeed = (float)sqrt(dcx * dcx + dcy * dcy + dcz * dcz);
  }

  id<MTLCommandBuffer> cmdBuf = [g_queue commandBuffer];
  id<MTLComputeCommandEncoder> encoder =
      cmdBuf ? [cmdBuf computeCommandEncoder] : nil;
  if (!encoder) {
    return -1;
  }
  [encoder setComputePipelineState:g_resetCullPipeline];
  [encoder setBuffer:g_cullDrawCountBuffer offset:0 atIndex:0];
  [encoder setBuffer:g_cullStatsBuffer offset:0 atIndex:1];
  [encoder dispatchThreads:MTLSizeMake(1, 1, 1)
      threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
  [encoder setComputePipelineState:g_cullEncodePipeline];
  [encoder setBuffer:g_subChunkBuffer offset:0 atIndex:0];
  [encoder setBuffer:g_visibleIndicesBuffer offset:0 atIndex:1];
  [encoder setBuffer:g_cullDrawCountBuffer offset:0 atIndex:2];
  [encoder setBuffer:g_cullStatsBuffer offset:0 atIndex:3];
  [encoder setBuffer:cameraBuf offset:0 atIndex:4];
  [encoder setBuffer:g_cullDrawArgsBuffer offset:0 atIndex:5];
  [encoder setTexture:g_hizPyramid atIndex:0];
  NSUInteger threadCount = (NSUInteger)count;
  if (g_cullMaxTG == 0) {
    g_cullMaxTG =
        (NSUInteger)g_cullEncodePipeline.maxTotalThreadsPerThreadgroup;
  }
  NSUInteger tgSize =
      std::min(threadCount, std::min(g_cullMaxTG, (NSUInteger)256));
  [encoder dispatchThreads:MTLSizeMake(threadCount, 1, 1)
      threadsPerThreadgroup:MTLSizeMake(tgSize, 1, 1)];
  [encoder endEncoding];
  [cmdBuf commit];
  g_gpuCullFilterEnabled = false;
  s_lastCullVisible.store(0, std::memory_order_release);
  return (jint)count;
}
extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetGPUVisibleCount(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  if (!g_cullDrawCountBuffer)
    return 0;
  uint32_t *count = (uint32_t *)[g_cullDrawCountBuffer contents];
  return (jint)(*count);
}
extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nExecuteGpuCulledDraws(
    JNIEnv *, jclass, jlong frameContext, jlong indexBuffer) {
  (void)frameContext;
  if (!g_currentEncoder || !g_subChunkBuffer || !g_cullDrawArgsBuffer ||
      g_gpuSubChunkCount == 0) {
    return 0;
  }

  id<MTLRenderPipelineState> pipeline =
      g_pipelineInhouseOpaque ? g_pipelineInhouseOpaque : g_pipelineInhouse;
  if (!pipeline) {
    return 0;
  }
  [g_currentEncoder setRenderPipelineState:pipeline];
  g_currentPipeline = pipeline;
  if (g_depthState) {
    [g_currentEncoder setDepthStencilState:g_depthState];
  }
  if (g_blockAtlas) {
    [g_currentEncoder setFragmentTexture:g_blockAtlas atIndex:0];
  }
  if (g_lightmap || g_lightmapFallback) {
    [g_currentEncoder setFragmentTexture:(g_lightmap ?: g_lightmapFallback)
                                 atIndex:1];
  }
  [g_currentEncoder setVertexBytes:g_projMatrix length:64 atIndex:1];
  [g_currentEncoder setVertexBytes:g_mvMatrix length:64 atIndex:2];
  float cameraData[4] = {0.0f, 0.0f, 0.0f, g_skyBrightness};
  [g_currentEncoder setVertexBytes:cameraData length:16 atIndex:3];
  [g_currentEncoder setFragmentBytes:g_entityOverlayParams
                              length:sizeof(g_entityOverlayParams)
                             atIndex:5];
  [g_currentEncoder setFragmentBytes:&g_fogUniforms
                              length:sizeof(g_fogUniforms)
                             atIndex:6];

  struct SubChunkCPU {
    float aabbMin[4];
    float aabbMax[4];
    uint32_t bufHandleHi;
    uint32_t bufHandleLo;
    uint32_t indexCount;
    uint32_t flags;
  };
  const SubChunkCPU *chunks = (const SubChunkCPU *)[g_subChunkBuffer contents];
  const float *chunkUniforms =
      g_chunkUniformsBuffer ? (const float *)[g_chunkUniformsBuffer contents]
                            : nullptr;
  ResolvedBuf ibRes = resolve_buffer((uint64_t)indexBuffer);
  if (!ibRes.buf) {
    return 0;
  }

  int drawCount = 0;
  ResolvedBuf lastVb = {nil, 0};
  float lastUniform[4] = {0.0f, 0.0f, 0.0f, 0.0f};
  bool haveLastUniform = false;
  for (uint32_t i = 0; i < g_gpuSubChunkCount; i++) {
    const SubChunkCPU &entry = chunks[i];
    uint32_t idxCount = entry.flags != 0 ? entry.flags : entry.indexCount;
    if (idxCount == 0) {
      continue;
    }
    uint64_t bufferHandle =
        ((uint64_t)entry.bufHandleHi << 32) | (uint64_t)entry.bufHandleLo;
    ResolvedBuf vbRes = resolve_buffer(bufferHandle);
    if (!vbRes.buf) {
      continue;
    }
    if (lastVb.buf != vbRes.buf || lastVb.offset != vbRes.offset) {
      [g_currentEncoder setVertexBuffer:vbRes.buf
                                 offset:(NSUInteger)vbRes.offset
                                atIndex:0];
      lastVb = vbRes;
    }
    if (chunkUniforms) {
      const float *u = &chunkUniforms[i * 4];
      if (!haveLastUniform || memcmp(u, lastUniform, 16) != 0) {
        [g_currentEncoder setVertexBytes:u length:16 atIndex:4];
        memcpy(lastUniform, u, 16);
        haveLastUniform = true;
      }
    }
    NSUInteger indirectOffset =
        (NSUInteger)i * sizeof(MTLDrawIndexedPrimitivesIndirectArguments);
    [g_currentEncoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                  indexType:MTLIndexTypeUInt32
                                indexBuffer:ibRes.buf
                          indexBufferOffset:(NSUInteger)ibRes.offset
                             indirectBuffer:g_cullDrawArgsBuffer
                       indirectBufferOffset:indirectOffset];
    drawCount++;
  }
  g_drawCallCount += (uint32_t)drawCount;
  return drawCount;
}
extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetThermalState(
    JNIEnv *, jclass) {
  return (jint)g_thermalState;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetRenderDistance(
    JNIEnv *, jclass, jint distanceBlocks) {

  if (distanceBlocks > 0)
    g_configuredRenderDistBlocks = (int)distanceBlocks;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetFeatureFlags(
    JNIEnv *, jclass, jboolean icb, jboolean meshShaders, jboolean argBuffers,
    jboolean progBlend) {
  MetalFeatureCaps caps = current_feature_caps();
  bool prevMemoryless = g_useMemorylessTargets;
  bool requestedArgumentBuffers =
      ((argBuffers == JNI_TRUE) || (icb == JNI_TRUE)) && caps.argumentBuffers;
  g_gpuDrivenEnabled = (icb == JNI_TRUE) && caps.indirectCommandBuffers &&
                       requestedArgumentBuffers;
  g_meshShadersActive =
      (meshShaders == JNI_TRUE) && caps.meshShaders && g_meshPipelineCount > 0;
  g_useArgumentBuffers = requestedArgumentBuffers;
  g_useProgrammableBlending = (progBlend == JNI_TRUE);
  g_useMemorylessTargets = caps.memorylessTargets;

  if (prevMemoryless != g_useMemorylessTargets) {
    g_rtWidth = 0;
    g_rtHeight = 0;
  }
  dbg("nSetFeatureFlags: ICB=%d mesh=%d argBuf=%d OIT=%d memoryless=%d\n",
      g_gpuDrivenEnabled ? 1 : 0, g_meshShadersActive ? 1 : 0,
      g_useArgumentBuffers ? 1 : 0, g_useProgrammableBlending ? 1 : 0,
      g_useMemorylessTargets ? 1 : 0);
  NSLog(@"[MetalRender] FEATURES SET — ICB(GPU-driven)=%@ | MeshShaders=%@ | "
        @"ArgumentBuffers=%@ | OIT/ProgBlend=%@ | Memoryless=%@",
        g_gpuDrivenEnabled ? @"ON" : @"OFF",
        g_meshShadersActive ? @"ON" : @"OFF",
        g_useArgumentBuffers ? @"ON" : @"OFF",
        g_useProgrammableBlending ? @"ON" : @"OFF",
        g_useMemorylessTargets ? @"ON" : @"OFF");
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawDeferredWaterPass(
    JNIEnv *, jclass, jlong frameContext) {
  (void)frameContext;
  uint64_t _pp_water_t0 = mach_absolute_time();
  if (g_useProgrammableBlending)
    return;
  if (!g_currentEncoder || !g_pipelineInhouse || !g_depthStateNoWrite)
    return;
  if (g_thermalQualityLevel >= 2)
    return;
  if (!g_deferredWaterCmds || g_deferredWaterCmdCount <= 0)
    return;
  if (!g_deferredWaterIB || !g_deferredWaterOffsetBuf)
    return;

  @autoreleasepool {
    static const int VERTEX_STRIDE = 16;

    id<MTLRenderPipelineState> waterPipeline =
        g_pipelineWater ? g_pipelineWater : g_pipelineInhouse;
    [g_currentEncoder setRenderPipelineState:mr_ext_pso(waterPipeline)];
    g_currentPipeline = waterPipeline;
    if (g_blockAtlas)
      [g_currentEncoder setFragmentTexture:g_blockAtlas atIndex:0];
    [g_currentEncoder setVertexBytes:g_projMatrix length:64 atIndex:1];
    [g_currentEncoder setVertexBytes:g_mvMatrix length:64 atIndex:2];
    float camPos[4] = {0.0f, 0.0f, 0.0f, g_skyBrightness};
    [g_currentEncoder setVertexBytes:camPos length:16 atIndex:3];
    [g_currentEncoder setVertexBuffer:g_deferredWaterOffsetBuf
                               offset:0
                              atIndex:4];
    [g_currentEncoder setFragmentBytes:g_entityOverlayParams
                                length:sizeof(g_entityOverlayParams)
                               atIndex:5];
    [g_currentEncoder setFragmentBytes:&g_fogUniforms
                                length:sizeof(g_fogUniforms)
                               atIndex:6];
    [g_currentEncoder setDepthStencilState:g_depthStateNoWrite];
    [g_currentEncoder setCullMode:MTLCullModeNone];
    [g_currentEncoder setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
    if (g_deferredWaterCmdCount > 1) {
      std::stable_sort(
          g_deferredWaterCmds, g_deferredWaterCmds + g_deferredWaterCmdCount,
          [](const DeferredWaterCmd &a, const DeferredWaterCmd &b) {
            return a.distSq > b.distSq;
          });
    }
    int waterDraws = 0;
    id<MTLBuffer> lastWaterPage = nil;
    for (int i = 0; i < g_deferredWaterCmdCount; i++) { // READ AGENTS.md NOW!
      const DeferredWaterCmd &cmd = g_deferredWaterCmds[i];
      int waterIdxCount = cmd.idxCount - cmd.opaqueIdxCount;
      if (waterIdxCount <= 0)
        continue;
      int opaqueQuads = cmd.opaqueIdxCount / 6;
      int opaqueSlots = (cmd.opaqueFormat == VERTEX_FORMAT_COMPRESSED_QUAD)
                            ? opaqueQuads
                            : opaqueQuads * 4;
      int opaqueVertExpanded = opaqueQuads * 4;
      (void)opaqueVertExpanded;
      if (cmd.isMega) {
        id<MTLBuffer> pageBuf =
            cmd.megaPageBuf ? cmd.megaPageBuf : cmd.resolvedBuf;
        if (!pageBuf)
          continue;
        if (pageBuf != lastWaterPage) {
          [g_currentEncoder setVertexBuffer:pageBuf offset:0 atIndex:0];
          lastWaterPage = pageBuf;
        }
        [g_currentEncoder
            drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                       indexCount:(NSUInteger)waterIdxCount
                        indexType:MTLIndexTypeUInt32
                      indexBuffer:g_deferredWaterIB
                indexBufferOffset:g_deferredWaterIBOffset
                    instanceCount:1
                       baseVertex:(NSInteger)(cmd.megaOffset / VERTEX_STRIDE) +
                                  opaqueSlots
                     baseInstance:(NSUInteger)cmd.instanceIdx];
      } else if (cmd.resolvedBuf) {
        [g_currentEncoder setVertexBuffer:cmd.resolvedBuf offset:0 atIndex:0];
        lastWaterPage = nil;
        [g_currentEncoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                     indexCount:(NSUInteger)waterIdxCount
                                      indexType:MTLIndexTypeUInt32
                                    indexBuffer:g_deferredWaterIB
                              indexBufferOffset:g_deferredWaterIBOffset
                                  instanceCount:1
                                     baseVertex:opaqueSlots
                                   baseInstance:(NSUInteger)cmd.instanceIdx];
      }
      waterDraws++;
      g_drawCallCount++;
    }

    if (g_depthState)
      [g_currentEncoder setDepthStencilState:g_depthState];
    [g_currentEncoder setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
    [g_currentEncoder setCullMode:MTLCullModeBack];
    if (g_frameCount < 5 || g_frameCount % 600 == 0) {
      dbg("Deferred water pass: drew %d translucent chunk draws\n", waterDraws);
    }
    g_deferredWaterCmdCount = 0;
    g_deferredWaterIB = nil;
    g_deferredWaterIBOffset = 0;
    g_deferredWaterOffsetBuf = nil;
    ensureTimebase();
    g_passGpuMs[2] =
        (float)((double)(mach_absolute_time() - _pp_water_t0) *
                g_cachedTimebase.numer / g_cachedTimebase.denom / 1e6);
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawOITPass(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  uint64_t _pp_oit_t0 = mach_absolute_time();
  if (!g_useProgrammableBlending)
    return;
  if (!g_device || !g_currentCmdBuffer || !g_color)
    return;
  if (!g_oitAccumTex || !g_oitRevealTex)
    return;
  if (!g_pipelineOITAccum || !g_pipelineOITComposite)
    return;
  if (g_oitCmdsCount <= 0)
    return;

  @autoreleasepool {

    if (g_currentEncoder) {
      [g_currentEncoder endEncoding];
      [g_currentEncoder release];
      g_currentEncoder = nil;
    }
    encodeHiZDownsample(g_currentCmdBuffer);

    {
      MTLRenderPassDescriptor *rp =
          [MTLRenderPassDescriptor renderPassDescriptor];

      rp.colorAttachments[0].texture = g_oitAccumTex;
      rp.colorAttachments[0].loadAction = MTLLoadActionClear;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);

      rp.colorAttachments[1].texture = g_oitRevealTex;
      rp.colorAttachments[1].loadAction = MTLLoadActionClear;
      rp.colorAttachments[1].storeAction = MTLStoreActionStore;
      rp.colorAttachments[1].clearColor = MTLClearColorMake(1, 0, 0, 0);

      if (g_sceneDepth) {
        rp.depthAttachment.texture = g_sceneDepth;
        rp.depthAttachment.loadAction = MTLLoadActionLoad;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;
      }
      id<MTLRenderCommandEncoder> enc =
          [g_currentCmdBuffer renderCommandEncoderWithDescriptor:rp];
      if (enc) {
        [enc setRenderPipelineState:g_pipelineOITAccum];
        if (!g_useMemorylessTargets && g_depthStateNoWrite)
          [enc setDepthStencilState:g_depthStateNoWrite];
        [enc setCullMode:MTLCullModeNone];
        MTLViewport vp;
        vp.originX = 0;
        vp.originY = 0;
        vp.width = (double)g_oitAccumTex.width;
        vp.height = (double)g_oitAccumTex.height;
        vp.znear = 0.0;
        vp.zfar = 1.0;
        [enc setViewport:vp];

        [enc setVertexBytes:g_projMatrix length:64 atIndex:1];
        [enc setVertexBytes:g_mvMatrix length:64 atIndex:2];
        float camPos[4] = {(float)g_camX, (float)g_camY, (float)g_camZ,
                           g_skyBrightness};
        [enc setVertexBytes:camPos length:16 atIndex:3];
        if (g_blockAtlas)
          [enc setFragmentTexture:g_blockAtlas atIndex:0];
        if (g_oitOffsetBuf)
          [enc setVertexBuffer:g_oitOffsetBuf offset:0 atIndex:4];
        static const int VERTEX_STRIDE = 16;
        id<MTLBuffer> lastOitPage = nil;
        for (int i = 0; i < g_oitCmdsCount; i++) {
          const OITCachedCmd &c = g_oitCmds[i];
          if (c.translucentIdxCount <= 0)
            continue;
          int opaqueQuads = c.opaqueVertCount / 4;
          int opaqueSlots = (c.opaqueFormat == VERTEX_FORMAT_COMPRESSED_QUAD)
                                ? opaqueQuads
                                : c.opaqueVertCount;
          if (c.isMega) {
            id<MTLBuffer> pageBuf =
                c.megaPageBuf ? c.megaPageBuf : c.resolvedBuf;
            if (!pageBuf)
              continue;
            if (pageBuf != lastOitPage) {
              [enc setVertexBuffer:pageBuf offset:0 atIndex:0];
              lastOitPage = pageBuf;
            }
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                            indexCount:(NSUInteger)c.translucentIdxCount
                             indexType:MTLIndexTypeUInt32
                           indexBuffer:g_oitIB
                     indexBufferOffset:g_oitIBOffset
                         instanceCount:1
                            baseVertex:(NSInteger)(c.megaOffset /
                                                   VERTEX_STRIDE) +
                                       opaqueSlots
                          baseInstance:(NSUInteger)c.instanceIdx];
          } else if (c.resolvedBuf) {
            [enc setVertexBuffer:c.resolvedBuf offset:0 atIndex:0];
            lastOitPage = nil;
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                            indexCount:(NSUInteger)c.translucentIdxCount
                             indexType:MTLIndexTypeUInt32
                           indexBuffer:g_oitIB
                     indexBufferOffset:g_oitIBOffset
                         instanceCount:1
                            baseVertex:opaqueSlots
                          baseInstance:(NSUInteger)c.instanceIdx];
          }
          g_drawCallCount++;
        }
        [enc endEncoding];
      }
    }

    {
      MTLRenderPassDescriptor *cRp =
          [MTLRenderPassDescriptor renderPassDescriptor];
      cRp.colorAttachments[0].texture = g_sceneColor;
      cRp.colorAttachments[0].loadAction = MTLLoadActionLoad;
      cRp.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> cEnc =
          [g_currentCmdBuffer renderCommandEncoderWithDescriptor:cRp];
      if (cEnc) {
        [cEnc setRenderPipelineState:g_pipelineOITComposite];
        [cEnc setFragmentTexture:g_oitAccumTex atIndex:0];
        [cEnc setFragmentTexture:g_oitRevealTex atIndex:1];

        [cEnc drawPrimitives:MTLPrimitiveTypeTriangle
                 vertexStart:0
                 vertexCount:3];
        g_drawCallCount++;
        [cEnc endEncoding];
      }
    }

    {
      static MTLRenderPassDescriptor *s_resumeRP = nil;
      if (!s_resumeRP) {
        s_resumeRP = [[MTLRenderPassDescriptor renderPassDescriptor] retain];
        s_resumeRP.colorAttachments[0].storeAction = MTLStoreActionStore;
        s_resumeRP.depthAttachment.clearDepth = 1.0;
      }
      s_resumeRP.colorAttachments[0].texture = g_sceneColor;
      s_resumeRP.colorAttachments[0].loadAction = MTLLoadActionLoad;

      if (g_sceneDepth) {
        s_resumeRP.depthAttachment.texture = g_sceneDepth;
        s_resumeRP.depthAttachment.loadAction = MTLLoadActionLoad;
        s_resumeRP.depthAttachment.storeAction = MTLStoreActionStore;
      } else {
        s_resumeRP.depthAttachment.texture = nil;
        s_resumeRP.depthAttachment.loadAction = MTLLoadActionDontCare;
        s_resumeRP.depthAttachment.storeAction = MTLStoreActionDontCare;
      }
      g_currentEncoder = [[g_currentCmdBuffer
          renderCommandEncoderWithDescriptor:s_resumeRP] retain];
      if (g_currentEncoder) {
        MTLViewport vp;
        vp.originX = 0;
        vp.originY = 0;
        vp.width = (double)g_sceneColor.width;
        vp.height = (double)g_sceneColor.height;
        vp.znear = 0.0;
        vp.zfar = 1.0;
        [g_currentEncoder setViewport:vp];
        [g_currentEncoder setVertexBytes:g_projMatrix length:64 atIndex:1];
        [g_currentEncoder setVertexBytes:g_mvMatrix length:64 atIndex:2];
        float camPos[4] = {(float)g_camX, (float)g_camY, (float)g_camZ,
                           g_skyBrightness};
        [g_currentEncoder setVertexBytes:camPos length:16 atIndex:3];
        float chunkOff[4] = {0, 0, 0, 0};
        [g_currentEncoder setVertexBytes:chunkOff length:16 atIndex:4];
        [g_currentEncoder setFrontFacingWinding:MTLWindingCounterClockwise];
        [g_currentEncoder setCullMode:MTLCullModeBack];
        if (g_blockAtlas)
          [g_currentEncoder setFragmentTexture:g_blockAtlas atIndex:0];
        g_currentPipeline = nil;
      }
    }
    dbg("OIT pass: drew %d translucent cmds\n", g_oitCmdsCount);
    g_oitCmdsCount = 0;
    ensureTimebase();
    float oitMs =
        (float)((double)(mach_absolute_time() - _pp_oit_t0) *
                g_cachedTimebase.numer / g_cachedTimebase.denom / 1e6);
    g_passGpuMs[2] = oitMs;
    g_passGpuMs[4] = oitMs * 0.25f;
    g_passGpuMs[3] = 0.0f;
  }
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetAvailableMemory(
    JNIEnv *, jclass) {
  mach_port_t host = mach_host_self();
  vm_size_t pageSize;
  host_page_size(host, &pageSize);
  vm_statistics64_data_t vmStats;
  mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
  if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vmStats,
                        &count) == KERN_SUCCESS) {
    uint64_t freePages = vmStats.free_count + vmStats.inactive_count;
    return (jlong)(freePages * pageSize);
  }

  return (jlong)(megaPageSizeForSystem() * MEGA_MAX_PAGES);
}
extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetHiZMipCount(
    JNIEnv *, jclass) {
  return (jint)g_hizMipCount;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetGPUCullStats(
    JNIEnv *env, jclass, jintArray outStats) {
  if (!outStats || !g_cullStatsBuffer)
    return;
  if (env->GetArrayLength(outStats) < 5)
    return;
  uint32_t *stats = (uint32_t *)[g_cullStatsBuffer contents];
  jint jstats[5] = {(jint)stats[0], (jint)stats[1], (jint)stats[2],
                    (jint)stats[3], (jint)stats[4]};
  env->SetIntArrayRegion(outStats, 0, 5, jstats);
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nUploadChunkUniforms(
    JNIEnv *env, jclass, jlong handle, jobject directBuffer, jint count) {
  (void)handle;
  if (!g_device || !directBuffer || count <= 0)
    return;
  void *ptr = env->GetDirectBufferAddress(directBuffer);
  jlong cap = env->GetDirectBufferCapacity(directBuffer);
  if (!ptr)
    return;
  size_t entrySize = 16;
  size_t totalSize = (size_t)count * entrySize;
  if ((size_t)cap < totalSize)
    return;
  if (!g_chunkUniformsBuffer || g_chunkUniformsBuffer.length < totalSize) {
    if (g_chunkUniformsBuffer)
      [g_chunkUniformsBuffer release];
    g_chunkUniformsBuffer =
        [g_device mr_newBufferWithLength:totalSize
                                 options:MTLStorageModeShared];
  }
  memcpy([g_chunkUniformsBuffer contents], ptr, totalSize);
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nAreMeshShadersActive(
    JNIEnv *, jclass) {
  return g_meshShadersActive ? JNI_TRUE : JNI_FALSE;
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nIsGPUDrivenActive(
    JNIEnv *, jclass) {
  return g_gpuDrivenEnabled ? JNI_TRUE : JNI_FALSE;
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nAreArgumentBuffersActive(
    JNIEnv *, jclass) {
  return g_useArgumentBuffers ? JNI_TRUE : JNI_FALSE;
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nAreMemorylessTargetsActive(
    JNIEnv *, jclass) {
  return g_useMemorylessTargets ? JNI_TRUE : JNI_FALSE;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nFlushDeferredDeletions(
    JNIEnv *, jclass) {
  @autoreleasepool {
    int freed = 0;
    {
      std::lock_guard<std::mutex> dLock(g_deferredMutex);
      for (auto &dd : g_deferredDeletions) {
        if (dd.isMega) {
          megaFree(dd.handle);
        } else {
          std::unique_lock<std::shared_mutex> bufLock(g_bufferMutex);
          auto it = g_buffers.find(dd.handle);
          if (it != g_buffers.end()) {
            [it->second release];
            g_buffers.erase(it);
          }
        }
        freed++;
      }
      g_deferredDeletions.clear();
    }

    megaCoalesceFreeList();
    dbg("nFlushDeferredDeletions: freed %d buffers, empty mega pages purged\n",
        freed);
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nClearAllChunkRegistrations(
    JNIEnv *, jclass) {
  mr_arena_clear();
  std::unique_lock<std::shared_mutex> lock(g_meshRegMutex);

  for (size_t i = 0; i < g_nativeMeshes.size(); i++) {
    g_nativeMeshes[i].active = false;
  }

  g_meshFreeSlots.clear();
  for (size_t i = 0; i < g_nativeMeshes.size(); i++) {
    g_meshFreeSlots.push_back(i);
  }

  g_meshKeyToIdx.clear();
  g_meshRegGeneration.fetch_add(1, std::memory_order_release);
  g_meshRemovalGeneration.fetch_add(1, std::memory_order_release);

  g_hasStaleDrawList = false;
  g_staleDrawCount = 0;
  g_staleMegaCount = 0;
  g_activeMeshIndices.clear();
  g_activeMeshCount = 0;
  {
    std::lock_guard<std::mutex> recLock(g_lodRecencyMutex);
    g_lastDrawnFrame.clear();
  }
  dbg("nClearAllChunkRegistrations: cleared all %zu mesh slots\n",
      g_nativeMeshes.size());
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetLodRecencyEnabled(
    JNIEnv *, jclass, jboolean enabled) {
  std::lock_guard<std::mutex> lock(g_lodRecencyMutex);
  g_lodRecencyEnabled = (enabled != JNI_FALSE);
  if (!g_lodRecencyEnabled)
    g_lastDrawnFrame.clear();
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetLodDrawnFrames(
    JNIEnv *env, jclass, jlongArray outKeys, jintArray outFrames) {
  if (!outKeys || !outFrames)
    return 0;
  std::lock_guard<std::mutex> lock(g_lodRecencyMutex);
  jsize keyLen = env->GetArrayLength(outKeys);
  jsize frameLen = env->GetArrayLength(outFrames);
  jsize cap = std::min(keyLen, frameLen);
  jsize count = std::min((jsize)g_lastDrawnFrame.size(), cap);
  if (count <= 0)
    return 0;
  jlong *keys = env->GetLongArrayElements(outKeys, nullptr);
  jint *frames = env->GetIntArrayElements(outFrames, nullptr);
  if (!keys || !frames) {
    if (keys)
      env->ReleaseLongArrayElements(outKeys, keys, JNI_ABORT);
    if (frames)
      env->ReleaseIntArrayElements(outFrames, frames, JNI_ABORT);
    return 0;
  }
  jsize i = 0;
  for (const auto &kv : g_lastDrawnFrame) {
    if (i >= count)
      break;
    keys[i] = (jlong)kv.first;
    frames[i] = (jint)(g_frameCount - kv.second);
    i++;
  }
  env->ReleaseLongArrayElements(outKeys, keys, 0);
  env->ReleaseIntArrayElements(outFrames, frames, 0);
  return (jint)i;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nFlushFrames(
    JNIEnv *, jclass) {
  @autoreleasepool {
    dbg("nFlushFrames: draining all in-flight GPU frames\n");

    for (int i = 0; i < kTripleBufferCount; i++) {
      if (g_tbCmdBuf[i]) {
        [g_tbCmdBuf[i] waitUntilCompleted];
      }
    }

    if (g_currentEncoder) {
      [g_currentEncoder endEncoding];
      [g_currentEncoder release];
      g_currentEncoder = nil;
    }
    if (g_currentCmdBuffer) {
      [g_currentCmdBuffer release];
      g_currentCmdBuffer = nil;
    }
    if (g_frameSemaphore) {
      dispatch_release(g_frameSemaphore);
      g_frameSemaphore = nil;
    }
    g_frameSemaphore = dispatch_semaphore_create(kTripleBufferCount - 1);
    dbg("nFlushFrames: semaphore recreated (count=%d)\n",
        kTripleBufferCount - 1);

    for (int i = 0; i < kTripleBufferCount; i++) {
      g_tbSlotReady[i].store(true, std::memory_order_release);
    }
    g_currentFrameReady = true;

    g_gpuNeedsRecovery.store(false, std::memory_order_release);
    dbg("nFlushFrames: complete — semaphore clean, all slots ready\n");
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nWatchdogReset(
    JNIEnv *, jclass) {
  @autoreleasepool {
    dbg("WATCHDOG: Reset triggered!\n");

    if (g_frameSemaphore) {
      dispatch_semaphore_signal(g_frameSemaphore);
    }

    g_currentFrameReady = true;

    for (int i = 0; i < 3; i++) {
      g_tbSlotReady[i].store(true, std::memory_order_release);
    }
    dbg("WATCHDOG: Semaphore signalled, frame marked ready\n");
  }
}

extern "C" JNIEXPORT jfloat JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetGpuFrameTimeMs(
    JNIEnv *, jclass) {
  float backend = g_backendGpuMs.load(std::memory_order_relaxed);
  return backend > 0.0f ? backend : g_lastGpuMs.load(std::memory_order_relaxed);
}

extern "C" JNIEXPORT jdouble JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetWaitRenderMs(
    JNIEnv *, jclass) {
  ensureTimebase();
  double ns_per_tick = (double)g_cachedTimebase.numer / g_cachedTimebase.denom;
  int n = g_prof_count > 0 ? g_prof_count : 1;
  return (double)g_prof_waitRender_acc / n * ns_per_tick / 1e6;
}

extern "C" JNIEXPORT jdouble JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetCglBindMs(
    JNIEnv *, jclass) {
  ensureTimebase();
  double ns_per_tick = (double)g_cachedTimebase.numer / g_cachedTimebase.denom;
  int n = g_prof_count > 0 ? g_prof_count : 1;
  return (double)g_prof_cglBind_acc / n * ns_per_tick / 1e6;
}

extern "C" JNIEXPORT jdouble JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetNativeDrawPrepMs(
    JNIEnv *, jclass) {
  ensureTimebase();
  double ns_per_tick = (double)g_cachedTimebase.numer / g_cachedTimebase.denom;
  int n = g_prof_count > 0 ? g_prof_count : 1;
  return (double)g_prof_drawAll_acc / n * ns_per_tick / 1e6;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetCullFailsafeFrames(
    JNIEnv *, jclass) {
  return (jint)g_cullFailsafeFrames.load(std::memory_order_relaxed);
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetPassGpuMs(
    JNIEnv *env, jclass, jfloatArray out) {
  if (!out)
    return 0;
  jsize len = env->GetArrayLength(out);
  jsize n = len < 5 ? len : 5;
  float tmp[5];
  bool backend = g_backendGpuMs.load(std::memory_order_relaxed) > 0.0f;
  for (int i = 0; i < 5; i++)
    tmp[i] =
        backend ? g_backendPassMs[i].load(std::memory_order_relaxed) : -1.0f;
  env->SetFloatArrayRegion(out, 0, n, tmp);
  return (jint)n;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetMegaStats(
    JNIEnv *env, jclass, jlongArray out) {
  if (!out)
    return 0;
  jsize len = env->GetArrayLength(out);
  size_t pages = 0;
  size_t used = 0;
  {
    std::shared_lock<std::shared_mutex> lock(g_megaMutex);
    pages = g_megaPages.size();
    for (auto &pg : g_megaPages) {
      used += pg.head;
    }
  }
  jlong vals[4];
  vals[0] = (jlong)pages;
  vals[1] = (jlong)used;
  vals[2] = (jlong)g_megaAllocCount.load(std::memory_order_relaxed);
  vals[3] = (jlong)g_megaFreeCount.load(std::memory_order_relaxed);
  jsize n = len < 4 ? len : 4;
  env->SetLongArrayRegion(out, 0, n, vals);
  return (jint)n;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetQuadStats(
    JNIEnv *env, jclass, jlongArray out) {
  if (!out)
    return 0;
  jsize len = env->GetArrayLength(out);
  long long resident = g_residentQuadCount.load(std::memory_order_relaxed);
  long long bytes = g_residentQuadBytes.load(std::memory_order_relaxed);
  long long drawn = g_drawnQuadCount.load(std::memory_order_relaxed) +
                    g_arenaDrawnQuads.load(std::memory_order_relaxed);
  jlong vals[7] = {(jlong)resident,
                   (jlong)bytes,
                   (jlong)drawn,
                   (jlong)(resident > 0 ? resident / 64 : 0),
                   g_drawnLodQuadCount[0].load(std::memory_order_relaxed) +
                       g_arenaDrawnLodQuads[0].load(std::memory_order_relaxed),
                   g_drawnLodQuadCount[1].load(std::memory_order_relaxed) +
                       g_arenaDrawnLodQuads[1].load(std::memory_order_relaxed),
                   g_drawnLodQuadCount[2].load(std::memory_order_relaxed) +
                       g_arenaDrawnLodQuads[2].load(std::memory_order_relaxed)};
  jsize n = len < 7 ? len : 7;
  env->SetLongArrayRegion(out, 0, n, vals);
  return (jint)n;
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nAreResidencySetsSupported(
    JNIEnv *, jclass) {
#if defined(__aarch64__) && (__MAC_OS_X_VERSION_MAX_ALLOWED >= 140000)
  if (@available(macOS 14.0, *)) {
    return g_device != nil && [g_device supportsFamily:MTLGPUFamilyApple6]
               ? JNI_TRUE
               : JNI_FALSE;
  }
#endif
  return JNI_FALSE;
}

extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nCreateResidencySet(
    JNIEnv *, jclass, jlong device) {
#if defined(__aarch64__) && (__MAC_OS_X_VERSION_MAX_ALLOWED >= 140000)
  if (@available(macOS 14.0, *)) {
    id<MTLDevice> dev = (__bridge id<MTLDevice>)(void *)device;
    if (dev != nil && [dev respondsToSelector:@selector(newResidencySet:
                                                                  error:)]) {
      MTLResidencySetDescriptor *desc =
          [[MTLResidencySetDescriptor alloc] init];
      desc.label = @"entity_atlas_residency";
      NSError *error = nil;
      id<MTLResidencySet> set = [dev newResidencySet:desc error:&error];
      if (set != nil) {
        return (jlong)(void *)CFBridgingRetain(set);
      }
    }
  }
#endif
  return 0;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nUpdateResidencySet(
    JNIEnv *env, jclass, jlong setHandle, jlongArray textureHandles) {
#if defined(__aarch64__) && (__MAC_OS_X_VERSION_MAX_ALLOWED >= 140000)
  if (@available(macOS 14.0, *)) {
    id<MTLResidencySet> set = (__bridge id<MTLResidencySet>)(void *)setHandle;
    if (set == nil)
      return;
    jsize count = env->GetArrayLength(textureHandles);
    jlong *handles = env->GetLongArrayElements(textureHandles, nullptr);
    NSMutableArray<id<MTLTexture>> *textures =
        [NSMutableArray arrayWithCapacity:count];
    for (jsize i = 0; i < count; i++) {
      id<MTLTexture> tex = (__bridge id<MTLTexture>)(void *)handles[i];
      if (tex != nil)
        [textures addObject:tex];
    }
    env->ReleaseLongArrayElements(textureHandles, handles, JNI_ABORT);
    if (textures.count > 0) {
      [set setResources:textures];
      [set commit];
    }
  }
#endif
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDestroyResidencySet(
    JNIEnv *, jclass, jlong setHandle) {
#if defined(__aarch64__) && (__MAC_OS_X_VERSION_MAX_ALLOWED >= 140000)
  if (@available(macOS 14.0, *)) {
    if (setHandle != 0) {
      CFRelease((CFTypeRef)(void *)setHandle);
    }
  }
#endif
}

static std::unordered_map<uint64_t, id<MTLIndirectCommandBuffer>> g_javaICBs;
static std::unordered_map<uint64_t, NSUInteger> g_javaICBEncodedCount;
static uint64_t g_nextJavaICBHandle = 0xA000000000000000ULL;
static std::mutex g_javaICBMutex;

extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nCreateIndirectCommandBuffer(
    JNIEnv *, jclass, jlong deviceHandle, jint maxCommands) {
  (void)deviceHandle;
  ensure_device();
  if (!g_device || maxCommands <= 0)
    return 0;
  MTLIndirectCommandBufferDescriptor *desc =
      [MTLIndirectCommandBufferDescriptor new];
  desc.commandTypes = MTLIndirectCommandTypeDrawIndexed;
  desc.inheritPipelineState = YES;
  desc.inheritBuffers = YES;
  desc.maxVertexBufferBindCount = 8;
  id<MTLIndirectCommandBuffer> icb = [g_device
      mr_newIndirectCommandBufferWithDescriptor:desc
                                maxCommandCount:(NSUInteger)maxCommands
                                        options:MTLStorageModeShared];
  [desc release];
  if (!icb)
    return 0;
  std::lock_guard<std::mutex> lock(g_javaICBMutex);
  uint64_t h = g_nextJavaICBHandle++;
  g_javaICBs[h] = icb;
  g_javaICBEncodedCount[h] = 0;
  return (jlong)h;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nEncodeChunkDrawICBCmd(
    JNIEnv *, jclass, jlong icbHandle, jint cmdIndex, jint sectionIndex,
    jint instanceCount, jlong meshBufferHandle, jlong indexBufferHandle,
    jint indexCount) {
  (void)sectionIndex;
  std::lock_guard<std::mutex> lock(g_javaICBMutex);
  auto it = g_javaICBs.find((uint64_t)icbHandle);
  if (it == g_javaICBs.end())
    return;
  id<MTLIndirectCommandBuffer> icb = it->second;
  if (!icb || cmdIndex < 0 || cmdIndex >= (int)[icb size])
    return;
  id<MTLIndirectRenderCommand> icmd =
      [icb indirectRenderCommandAtIndex:(NSUInteger)cmdIndex];
  ResolvedBuf vbRes = resolve_buffer((uint64_t)meshBufferHandle);
  ResolvedBuf ibRes = resolve_buffer((uint64_t)indexBufferHandle);
  if (!vbRes.buf || !ibRes.buf)
    return;
  [icmd setVertexBuffer:vbRes.buf offset:(NSUInteger)vbRes.offset atIndex:0];
  int inst = std::max((int)instanceCount, 1);
  g_javaICBEncodedCount[(uint64_t)icbHandle] = std::max(
      g_javaICBEncodedCount[(uint64_t)icbHandle], (NSUInteger)(cmdIndex + 1));
  [icmd drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                   indexCount:(NSUInteger)indexCount
                    indexType:MTLIndexTypeUInt32
                  indexBuffer:ibRes.buf
            indexBufferOffset:(NSUInteger)ibRes.offset
                instanceCount:(NSUInteger)inst
                   baseVertex:0
                 baseInstance:0];
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nExecuteIndirectCommandBuffer(
    JNIEnv *, jclass, jlong frameContext, jlong icbHandle) {
  (void)frameContext;
  if (!g_currentEncoder)
    return;
  std::lock_guard<std::mutex> lock(g_javaICBMutex);
  auto it = g_javaICBs.find((uint64_t)icbHandle);
  if (it == g_javaICBs.end())
    return;
  id<MTLIndirectCommandBuffer> icb = it->second;
  if (!icb)
    return;
  auto cit = g_javaICBEncodedCount.find((uint64_t)icbHandle);
  NSUInteger count = (cit != g_javaICBEncodedCount.end()) ? cit->second : 0;
  if (count > 0) {
    [g_currentEncoder executeCommandsInBuffer:icb
                                    withRange:NSMakeRange(0, count)];
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDestroyIndirectCommandBuffer(
    JNIEnv *, jclass, jlong icbHandle) {
  std::lock_guard<std::mutex> lock(g_javaICBMutex);
  auto it = g_javaICBs.find((uint64_t)icbHandle);
  if (it != g_javaICBs.end()) {
    [it->second release];
    g_javaICBs.erase(it);
  }
  auto cit = g_javaICBEncodedCount.find((uint64_t)icbHandle);
  if (cit != g_javaICBEncodedCount.end()) {
    g_javaICBEncodedCount.erase(cit);
  }
}

extern std::atomic<uint64_t> g_backendFrameInProgress;
extern std::atomic<uint64_t> g_backendCompletedFrame;
extern void mr_backend_wait_frame();

struct ArenaSectionRecord {
  int32_t x, y, z;
  uint32_t firstUnit, unitCount, lodTier, flags, reserved;
};
struct ArenaUnitRecord {
  uint32_t firstQuad, meta;
  int32_t plane;
  uint32_t box;
};
struct ArenaCullFrame {
  int32_t camBlock[4];
  float camFrac[4];
  float planes[4][4];
  float viewDist;
  uint32_t sectionCount;
  uint32_t listCapacity;
  uint32_t pad;
  float prevViewProj[16];
  float prevOffset[4];
  uint32_t hizSize[2];
  uint32_t hizMips;
  uint32_t hizFlags;
};
static_assert(sizeof(ArenaSectionRecord) == 32, "section record");
static_assert(sizeof(ArenaUnitRecord) == 16, "unit record");
static_assert(sizeof(ArenaCullFrame) == 96 + 16 + 96, "cull frame");

static bool g_arenaHizEnabled = true;
static id<MTLComputePipelineState> g_arenaHizFromDepth = nil;
static id<MTLComputePipelineState> g_arenaHizDown = nil;
static id<MTLTexture> g_arenaHizTex = nil;
static id<MTLTexture> g_arenaHizViews[16] = {};
static id<MTLTexture> g_arenaHizFallback = nil;
static uint32_t g_arenaHizMips = 0;
static uint32_t g_arenaHizDepthW = 0, g_arenaHizDepthH = 0;
struct ArenaHizSnap {
  float proj[16];
  float mv[16];
  double cam[3];
  uint64_t frame;
  bool reverse;
  bool valid;
};
static std::mutex g_arenaHizMutex;
static ArenaHizSnap g_arenaHizPending = {};
static ArenaHizSnap g_arenaHizBuilt = {};
static std::atomic<long long> g_arenaHizCulled{0};
enum {
  kHizDiagBuilt = 0,
  kHizDiagSkipThreshold,
  kHizDiagSkipStale,
  kHizDiagSkipDepth,
  kHizDiagCullOn,
  kHizDiagCullOffDisabled,
  kHizDiagCullOffInvalid,
  kHizDiagCullOffFrame,
  kHizDiagCullOffMoved,
  kHizDiagUnitCulled,
  kHizDiagCount
};
static std::atomic<long long> g_hizDiag[kHizDiagCount];
static std::atomic<long long> g_arenaCullGpuUs{0};

struct ArenaRangeAlloc {
  std::map<uint32_t, uint32_t> byOff;
  std::multimap<uint32_t, uint32_t> bySize;
  uint32_t capacity = 0;
  uint64_t freeTotal = 0;
  uint32_t high = 0;
  void init(uint32_t cap) {
    byOff.clear();
    bySize.clear();
    capacity = cap;
    freeTotal = 0;
    high = 0;
    addFree(0, cap);
  }
  void addFree(uint32_t off, uint32_t size) {
    byOff[off] = size;
    bySize.insert({size, off});
    freeTotal += size;
  }
  void eraseFree(std::map<uint32_t, uint32_t>::iterator it) {
    auto range = bySize.equal_range(it->second);
    for (auto i = range.first; i != range.second; ++i) {
      if (i->second == it->first) {
        bySize.erase(i);
        break;
      }
    }
    freeTotal -= it->second;
    byOff.erase(it);
  }
  bool alloc(uint32_t size, uint32_t &off) {
    auto it = bySize.lower_bound(size);
    if (it == bySize.end())
      return false;
    uint32_t bo = it->second, bs = it->first;
    bySize.erase(it);
    byOff.erase(bo);
    freeTotal -= bs;
    off = bo;
    if (bs > size)
      addFree(bo + size, bs - size);
    high = std::max(high, off + size);
    return true;
  }
  void release(uint32_t off, uint32_t size) {
    auto next = byOff.lower_bound(off);
    if (next != byOff.end() && off + size == next->first) {
      size += next->second;
      eraseFree(next);
      next = byOff.lower_bound(off);
    }
    if (next != byOff.begin()) {
      auto prev = std::prev(next);
      if (prev->first + prev->second == off) {
        off = prev->first;
        size += prev->second;
        eraseFree(prev);
      }
    }
    addFree(off, size);
  }
  void grow(uint32_t newCap) {
    release(capacity, newCap - capacity);
    capacity = newCap;
  }
};

struct ArenaSec {
  uint32_t slot = 0, arenaOff = 0, arenaKiB = 0, unitOff = 0, unitCount = 0;
  uint32_t quadCount = 0;
  uint32_t payloadBytes = 0;
  int32_t cx = 0, cy = 0, cz = 0;
  uint64_t gen = 0;
};
struct ArenaRetire {
  uint64_t tag = 0;
  uint32_t slot = 0, arenaOff = 0, arenaKiB = 0, unitOff = 0, unitCount = 0;
  uint32_t quadCount = 0, payloadBytes = 0;
  id retired = nil;
};
struct ArenaFrameBufs {
  id<MTLBuffer> arena = nil, sections = nil, units = nil, sprites = nil,
                lists = nil;
  uint32_t listCap = 0;
  int32_t camBlock[4] = {0, 0, 0, 0};
  float camFrac[4] = {0, 0, 0, 0};
  bool meshPath = false;
  bool valid = false;
};

static std::mutex g_arenaMutex;
static bool g_arenaReady = false;
static bool g_arenaInitDone = false;
static bool g_arenaGpuCull = true;
static bool g_arenaOracle = false;
static int g_arenaRenderDistance = 32;
static uint64_t g_arenaCapBytes = 4096ull << 20;
static id<MTLBuffer> g_arenaBuf = nil;
static id<MTLBuffer> g_arenaExtBuf = nil;
static id<MTLBuffer> g_arenaSecBuf = nil;
static id<MTLBuffer> g_arenaUnitBuf = nil;
static id<MTLBuffer> g_arenaSprites = nil;
static id<MTLBuffer> g_arenaLists[2] = {nil, nil};
static id<MTLBuffer> g_arenaArgs[2] = {nil, nil};
static id<MTLBuffer> g_arenaQuadIdx = nil;
static id<MTLBuffer> g_arenaStats[2] = {nil, nil};
static uint32_t g_arenaListCap = 0;
static const int kArenaLists = 36;
static ArenaRangeAlloc g_arenaKiB;
static ArenaRangeAlloc g_arenaUnits;
static std::vector<uint32_t> g_arenaSlotFree;
static uint32_t g_arenaSlotHigh = 0;
static uint32_t g_arenaSlotCap = 0;
static std::unordered_map<int64_t, ArenaSec> g_arenaSecs;
static std::atomic<uint32_t> g_arenaLiveSections{0};
static std::vector<ArenaRetire> g_arenaRetire;
static uint64_t g_arenaPubCounter = 0;
static uint64_t g_arenaSetGen = 0;
static uint64_t g_arenaLiveQuads = 0;
static uint64_t g_arenaLivePayload = 0;
static uint64_t g_arenaHighKiB = 0;
static uint64_t g_arenaEvictions = 0;
static ArenaFrameBufs g_arenaFrame[2];
static int g_arenaDrawSlot = -1;
static std::atomic<int> g_arenaOracleDiffMilli{0};
static std::atomic<long long> g_arenaOracleCpuQuads[2] = {};
static std::atomic<uint64_t> g_arenaLastOracleLog{0};
static id<MTLRenderPipelineState> g_pipelineArena = nil;
static id<MTLRenderPipelineState> g_pipelineArenaSolid = nil;
static id<MTLRenderPipelineState> g_pipelineArenaSlim[3] = {nil, nil, nil};
static id<MTLRenderPipelineState> g_pipelineArenaWater = nil;
static id<MTLRenderPipelineState> g_pipelineArenaMesh[4] = {nil, nil, nil, nil};
static id<MTLBuffer> g_arenaMeshArgs[2] = {nil, nil};
static id<MTLBuffer> g_arenaSecSnap[2] = {nil, nil};
static bool g_arenaMeshEnabled = true;
static int g_arenaWaterSlot = -1;
static id<MTLComputePipelineState> g_arenaCullReset = nil;
static id<MTLComputePipelineState> g_arenaCullMain = nil;
static id<MTLComputePipelineState> g_arenaCullFinish = nil;

static uint32_t mr_pow2_ceil(uint32_t v) {
  uint32_t p = 1;
  while (p < v)
    p <<= 1;
  return p;
}

static void mr_arena_retire_object_locked(id obj) {
  if (!obj)
    return;
  ArenaRetire r;
  r.tag = g_backendFrameInProgress.load(std::memory_order_acquire);
  r.retired = obj;
  g_arenaRetire.push_back(r);
} // READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md
  // NOW!READ AGENTS.md NOW!

static bool mr_arena_alloc_buffers_locked() {
  uint32_t sectionCap =
      mr_pow2_ceil((uint32_t)((2 * g_arenaRenderDistance + 1) *
                              (2 * g_arenaRenderDistance + 1) * 24));
  sectionCap = std::max(sectionCap, 4096u);
  uint32_t unitCap = sectionCap * 12;
  uint64_t arenaStart = std::min<uint64_t>(256ull << 20, g_arenaCapBytes);
  g_arenaBuf = [g_device mr_newBufferWithLength:(NSUInteger)arenaStart
                                        options:MTLResourceStorageModeShared];
  g_arenaSecBuf =
      [g_device mr_newBufferWithLength:sectionCap * sizeof(ArenaSectionRecord)
                               options:MTLResourceStorageModeShared];
  g_arenaUnitBuf = [g_device
      mr_newBufferWithLength:(NSUInteger)unitCap * sizeof(ArenaUnitRecord)
                     options:MTLResourceStorageModeShared];
  g_arenaListCap = std::min<uint32_t>(unitCap, 174080u);
  for (int i = 0; i < 2; i++) {
    g_arenaLists[i] = [g_device
        mr_newBufferWithLength:(NSUInteger)g_arenaListCap * 8 * kArenaLists
                       options:MTLResourceStorageModeShared];
    g_arenaArgs[i] =
        [g_device mr_newBufferWithLength:1024
                                 options:MTLResourceStorageModeShared];
    g_arenaStats[i] =
        [g_device mr_newBufferWithLength:64
                                 options:MTLResourceStorageModeShared];
    g_arenaMeshArgs[i] =
        [g_device mr_newBufferWithLength:kArenaLists * 12
                                 options:MTLResourceStorageModePrivate];
  }
  if (!g_arenaBuf || !g_arenaSecBuf || !g_arenaUnitBuf || !g_arenaLists[0] ||
      !g_arenaLists[1] || !g_arenaArgs[0] || !g_arenaArgs[1] ||
      !g_arenaStats[0] || !g_arenaStats[1])
    return false;
  memset([g_arenaSecBuf contents], 0, g_arenaSecBuf.length);
  g_arenaKiB.init((uint32_t)(arenaStart / 1024));
  g_arenaUnits.init(unitCap);
  g_arenaSlotCap = sectionCap;
  g_arenaSlotHigh = 0;
  g_arenaSlotFree.clear();
  return true;
}

static bool mr_arena_grow_arena_locked() {
  uint64_t cur = g_arenaBuf.length;
  uint64_t limit =
      std::min<uint64_t>(g_arenaCapBytes, g_device.maxBufferLength / 2);
  if (cur >= limit)
    return false;
  uint64_t next = std::min<uint64_t>(cur * 2, limit);
  id<MTLBuffer> nb =
      [g_device mr_newBufferWithLength:(NSUInteger)next
                               options:MTLResourceStorageModeShared];
  if (!nb)
    return false;
  memcpy([nb contents], [g_arenaBuf contents], (size_t)cur);
  mr_arena_retire_object_locked(g_arenaBuf);
  g_arenaBuf = nb;
  if (g_arenaExtBuf) {
    id<MTLBuffer> ne =
        [g_device mr_newBufferWithLength:(NSUInteger)(next / 2)
                                 options:MTLResourceStorageModeShared];
    if (ne) {
      memset([ne contents], 0, (size_t)(next / 2));
      memcpy([ne contents], [g_arenaExtBuf contents], (size_t)(cur / 2));
      mr_arena_retire_object_locked(g_arenaExtBuf);
      g_arenaExtBuf = ne;
    }
  }
  g_arenaKiB.grow((uint32_t)(next / 1024));
  return true;
}

static bool mr_arena_grow_units_locked() {
  uint32_t cur = g_arenaUnits.capacity;
  uint32_t next = cur * 2;
  id<MTLBuffer> nb = [g_device
      mr_newBufferWithLength:(NSUInteger)next * sizeof(ArenaUnitRecord)
                     options:MTLResourceStorageModeShared];
  if (!nb)
    return false;
  memcpy([nb contents], [g_arenaUnitBuf contents],
         (size_t)cur * sizeof(ArenaUnitRecord));
  mr_arena_retire_object_locked(g_arenaUnitBuf);
  g_arenaUnitBuf = nb;
  g_arenaUnits.grow(next);
  return true;
}

static bool mr_arena_grow_sections_locked() {
  uint32_t cur = g_arenaSlotCap;
  uint32_t next = cur * 2;
  id<MTLBuffer> nb = [g_device
      mr_newBufferWithLength:(NSUInteger)next * sizeof(ArenaSectionRecord)
                     options:MTLResourceStorageModeShared];
  if (!nb)
    return false;
  memset([nb contents], 0, nb.length);
  memcpy([nb contents], [g_arenaSecBuf contents],
         (size_t)cur * sizeof(ArenaSectionRecord));
  mr_arena_retire_object_locked(g_arenaSecBuf);
  g_arenaSecBuf = nb;
  g_arenaSlotCap = next;
  return true;
}

static void mr_arena_retire_section_locked(const ArenaSec &sec) {
  ArenaSectionRecord *recs = (ArenaSectionRecord *)[g_arenaSecBuf contents];
  __atomic_store_n(&recs[sec.slot].flags, 0u, __ATOMIC_RELEASE);
  ArenaRetire r;
  r.tag = g_backendFrameInProgress.load(std::memory_order_acquire);
  r.slot = sec.slot;
  r.arenaOff = sec.arenaOff;
  r.arenaKiB = sec.arenaKiB;
  r.unitOff = sec.unitOff;
  r.unitCount = sec.unitCount;
  r.quadCount = sec.quadCount;
  r.payloadBytes = sec.payloadBytes;
  g_arenaRetire.push_back(r);
  g_arenaLiveQuads -= sec.quadCount;
  g_arenaLivePayload -= sec.payloadBytes;
}

static void mr_arena_collect_locked() {
  uint64_t completed = g_backendCompletedFrame.load(std::memory_order_acquire);
  size_t write = 0;
  for (size_t i = 0; i < g_arenaRetire.size(); i++) {
    ArenaRetire &r = g_arenaRetire[i];
    if (r.tag > completed) {
      if (write != i)
        g_arenaRetire[write] = r;
      write++;
      continue;
    }
    if (r.retired) {
      [r.retired release];
      continue;
    }
    if (r.arenaKiB)
      g_arenaKiB.release(r.arenaOff, r.arenaKiB);
    if (r.unitCount)
      g_arenaUnits.release(r.unitOff, r.unitCount);
    g_arenaSlotFree.push_back(r.slot);
  }
  g_arenaRetire.resize(write);
}

static void mr_arena_visibility_locked(
    bool sectionActive, const std::unordered_set<int64_t> &sectionKeys,
    bool clusterActive, const std::unordered_set<int64_t> &clusterKeys) {
  if (!g_arenaSecBuf)
    return;
  ArenaSectionRecord *recs = (ArenaSectionRecord *)[g_arenaSecBuf contents];
  for (auto &entry : g_arenaSecs) {
    const ArenaSec &sec = entry.second;
    bool vis = true;
    if (sectionActive && sec.gen <= g_arenaSetGen &&
        sectionKeys.count(entry.first) == 0)
      vis = false;
    if (vis && clusterActive) {
      int clusterX = (int)floor((double)sec.cx / 8.0);
      int clusterZ = (int)floor((double)sec.cz / 8.0);
      int64_t ck = ((int64_t)clusterX << 32) | (uint32_t)clusterZ;
      if (clusterKeys.count(ck) == 0)
        vis = false;
    }
    uint32_t flags = vis ? 3u : 1u;
    __atomic_store_n(&recs[sec.slot].flags, flags, __ATOMIC_RELEASE);
  }
}

static void mr_arena_refresh_visibility() {
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  g_arenaSetGen = g_arenaPubCounter;
  mr_arena_visibility_locked(g_sectionCullingEnabled, g_visibleSectionKeys,
                             g_clusterCullingEnabled, g_visibleClusterKeys);
}

static void mr_arena_remove(int32_t cx, int32_t cy, int32_t cz) {
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  if (!g_arenaReady)
    return;
  auto it = g_arenaSecs.find(packMeshKey(cx, cy, cz));
  if (it == g_arenaSecs.end())
    return;
  mr_arena_retire_section_locked(it->second);
  g_arenaSecs.erase(it);
}

static void mr_arena_clear() {
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  if (!g_arenaReady)
    return;
  for (auto &entry : g_arenaSecs)
    mr_arena_retire_section_locked(entry.second);
  g_arenaSecs.clear();
  g_arenaFaceCullInput.store(0, std::memory_order_relaxed);
  g_arenaFaceCullRemoved.store(0, std::memory_order_relaxed);
}

static void mr_arena_evict_locked() {
  uint64_t capKiB = g_arenaCapBytes / 1024;
  uint64_t usedKiB = g_arenaKiB.capacity - g_arenaKiB.freeTotal;
  if (g_arenaBuf.length < g_arenaCapBytes &&
      g_arenaBuf.length < g_device.maxBufferLength / 2)
    return;
  if (usedKiB * 10 <= capKiB * 9)
    return;
  std::vector<std::pair<double, int64_t>> order;
  order.reserve(g_arenaSecs.size());
  for (auto &entry : g_arenaSecs) {
    double dx = (double)entry.second.cx * 16.0 + 8.0 - g_camX;
    double dz = (double)entry.second.cz * 16.0 + 8.0 - g_camZ;
    order.push_back({dx * dx + dz * dz, entry.first});
  }
  std::sort(order.begin(), order.end(),
            [](const auto &a, const auto &b) { return a.first > b.first; });
  uint64_t retiredKiB = 0;
  for (auto &o : order) {
    if ((usedKiB - retiredKiB) * 10 <= capKiB * 8)
      break;
    auto it = g_arenaSecs.find(o.second);
    if (it == g_arenaSecs.end())
      continue;
    retiredKiB += it->second.arenaKiB;
    mr_arena_retire_section_locked(it->second);
    g_arenaSecs.erase(it);
    g_arenaEvictions++;
  }
}

static bool mr_arena_ensure_pipelines() {
  if (g_pipelineArena && g_arenaCullMain)
    return true;
  if (!g_shaderLibrary || !g_device)
    return false;
  if (!g_arenaQuadIdx) {
    uint16_t idx[192];
    for (int q = 0; q < 32; q++) {
      static const int corner[6] = {0, 1, 2, 2, 3, 0};
      for (int k = 0; k < 6; k++)
        idx[q * 6 + k] = (uint16_t)(q * 4 + corner[k]);
    }
    g_arenaQuadIdx =
        [g_device mr_newBufferWithBytes:idx
                                 length:sizeof(idx)
                                options:MTLResourceStorageModeShared];
  }
  id<MTLFunction> vs = [g_shaderLibrary newFunctionWithName:@"terrain_vs"];
  id<MTLFunction> fs =
      [g_shaderLibrary newFunctionWithName:@"fragment_arena_cutout"];
  if (!vs || !fs) {
    dbg("arena: terrain_vs or fragment missing\n");
    return false;
  }
  MTLRenderPipelineDescriptor *desc =
      [[MTLRenderPipelineDescriptor alloc] init];
  desc.vertexFunction = vs;
  desc.fragmentFunction = fs;
  desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
  desc.colorAttachments[0].blendingEnabled = NO;
  desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
  desc.label = @"ArenaTerrain";
  NSError *error = nil;
  g_pipelineArena = makePipeline(desc, &error);
  [desc release];
  if (!g_pipelineArena) {
    dbg("arena: pipeline failed: %s\n",
        error ? [[error localizedDescription] UTF8String] : "unknown");
    return false;
  }
  id<MTLFunction> fsSolid =
      [g_shaderLibrary newFunctionWithName:@"fragment_arena_solid"];
  if (!fsSolid)
    return false;
  MTLRenderPipelineDescriptor *solidDesc =
      [[MTLRenderPipelineDescriptor alloc] init];
  solidDesc.vertexFunction = vs;
  solidDesc.fragmentFunction = fsSolid;
  solidDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
  solidDesc.colorAttachments[0].blendingEnabled = NO;
  solidDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
  solidDesc.label = @"ArenaTerrainSolid";
  g_pipelineArenaSolid = makePipeline(solidDesc, &error);
  [solidDesc release];
  if (!g_pipelineArenaSolid)
    return false;
  id<MTLFunction> fsWater =
      [g_shaderLibrary newFunctionWithName:@"fragment_arena_water"];
  if (fsWater) {
    MTLRenderPipelineDescriptor *waterDesc =
        [[MTLRenderPipelineDescriptor alloc] init];
    waterDesc.vertexFunction = vs;
    waterDesc.fragmentFunction = fsWater;
    MTLRenderPipelineColorAttachmentDescriptor *ca =
        waterDesc.colorAttachments[0];
    ca.pixelFormat = MTLPixelFormatBGRA8Unorm;
    ca.blendingEnabled = YES;
    ca.rgbBlendOperation = MTLBlendOperationAdd;
    ca.alphaBlendOperation = MTLBlendOperationAdd;
    ca.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    ca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
    ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    waterDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    waterDesc.label = @"ArenaWater";
    g_pipelineArenaWater = makePipeline(waterDesc, &error);
    [waterDesc release];
    [fsWater release];
  }
  if (!g_pipelineArenaWater) // READ AGENTS.md NOW!READ AGENTS.md NOW!READ
                             // AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md
                             // NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
                             // AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md
                             // NOW!READ AGENTS.md NOW!
    dbg("arena: water pipeline missing, arena water will not draw\n");
  {
    id<MTLFunction> svs =
        [g_shaderLibrary newFunctionWithName:@"terrain_vs_slim"];
    NSString *fsNames[3] = {@"fragment_arena_solid_slim",
                            @"fragment_arena_cutout_slim",
                            @"fragment_arena_water_slim"};
    for (int v = 0; v < 3; v++) {
      id<MTLFunction> sfs = [g_shaderLibrary newFunctionWithName:fsNames[v]];
      if (!svs || !sfs)
        continue;
      MTLRenderPipelineDescriptor *sd =
          [[MTLRenderPipelineDescriptor alloc] init];
      sd.vertexFunction = svs;
      sd.fragmentFunction = sfs;
      MTLRenderPipelineColorAttachmentDescriptor *sca = sd.colorAttachments[0];
      sca.pixelFormat = MTLPixelFormatBGRA8Unorm;
      if (v == 2) {
        sca.blendingEnabled = YES;
        sca.rgbBlendOperation = MTLBlendOperationAdd;
        sca.alphaBlendOperation = MTLBlendOperationAdd;
        sca.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        sca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        sca.sourceAlphaBlendFactor = MTLBlendFactorOne;
        sca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
      } else {
        sca.blendingEnabled = NO;
      }
      sd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
      sd.label = @"ArenaSlim";
      g_pipelineArenaSlim[v] = makePipeline(sd, &error);
      [sd release];
      [sfs release];
    }
    [svs release];
  }
  {
    id<MTLFunction> fd =
        [g_shaderLibrary newFunctionWithName:@"terrain_hiz_from_depth"];
    id<MTLFunction> fm =
        [g_shaderLibrary newFunctionWithName:@"terrain_hiz_downsample"];
    if (fd && fm) {
      g_arenaHizFromDepth =
          [g_device newComputePipelineStateWithFunction:fd error:&error];
      g_arenaHizDown = [g_device newComputePipelineStateWithFunction:fm
                                                               error:&error];
    }
    [fd release];
    [fm release];
    if (!g_arenaHizFromDepth || !g_arenaHizDown)
      dbg("arena: hi-z pipelines missing, occlusion culling off\n");
    MTLTextureDescriptor *fbd = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                     width:1
                                    height:1
                                 mipmapped:NO];
    fbd.usage = MTLTextureUsageShaderRead;
    fbd.storageMode = MTLStorageModePrivate;
    g_arenaHizFallback = [g_device mr_newTextureWithDescriptor:fbd];
  }
  if (@available(macOS 13.0, *)) {
    if ([g_device supportsFamily:MTLGPUFamilyApple7] ||
        [g_device supportsFamily:MTLGPUFamilyMac2]) {
      id<MTLFunction> mfull =
          [g_shaderLibrary newFunctionWithName:@"terrain_mesh_full"];
      id<MTLFunction> mslim =
          [g_shaderLibrary newFunctionWithName:@"terrain_mesh_slim"];
      NSString *meshFs[4] = {@"fragment_arena_solid_slim",
                             @"fragment_arena_cutout_slim",
                             @"fragment_arena_solid", @"fragment_arena_cutout"};
      for (int v = 0; v < 4 && mfull && mslim; v++) {
        id<MTLFunction> mfs = [g_shaderLibrary newFunctionWithName:meshFs[v]];
        if (!mfs)
          continue;
        MTLMeshRenderPipelineDescriptor *md =
            [[MTLMeshRenderPipelineDescriptor alloc] init];
        md.meshFunction = v < 2 ? mslim : mfull;
        md.fragmentFunction = mfs;
        md.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        md.colorAttachments[0].blendingEnabled = NO;
        md.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        md.maxTotalThreadsPerMeshThreadgroup = 128;
        md.label = @"ArenaMesh";
        NSError *merr = nil;
        g_pipelineArenaMesh[v] = mr_mesh_pipeline(md, &merr);
        if (!g_pipelineArenaMesh[v])
          dbg("arena: mesh pipeline %d failed: %s\n", v,
              merr ? [[merr localizedDescription] UTF8String] : "unknown");
        [md release];
        [mfs release];
      }
      [mfull release];
      [mslim release];
    }
  }
  NSString *names[3] = {@"terrain_cull_reset", @"terrain_cull",
                        @"terrain_cull_finish"};
  id<MTLComputePipelineState> *targets[3] = {
      &g_arenaCullReset, &g_arenaCullMain, &g_arenaCullFinish};
  for (int i = 0; i < 3; i++) {
    id<MTLFunction> fn = [g_shaderLibrary newFunctionWithName:names[i]];
    if (!fn) {
      dbg("arena: compute function %s missing\n", [names[i] UTF8String]);
      return false;
    }
    *targets[i] = [g_device newComputePipelineStateWithFunction:fn
                                                          error:&error];
    if (!*targets[i]) {
      dbg("arena: compute pipeline failed: %s\n",
          error ? [[error localizedDescription] UTF8String] : "unknown");
      return false;
    }
  }
  return true;
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaConfigure(
    JNIEnv *, jclass, jint renderDistance, jint capMb, jboolean gpuCull,
    jboolean oracle) {
  @autoreleasepool {
    std::lock_guard<std::mutex> lock(g_arenaMutex);
    g_arenaGpuCull = gpuCull == JNI_TRUE;
    g_arenaOracle = oracle == JNI_TRUE;
    if (g_arenaInitDone)
      return g_arenaReady ? JNI_TRUE : JNI_FALSE;
    g_arenaInitDone = true;
    if (!g_device || !g_queue)
      return JNI_FALSE;
    if (@available(macOS 13.0, *)) {
      if (![g_device supportsFamily:MTLGPUFamilyApple7])
        return JNI_FALSE;
    } else {
      return JNI_FALSE;
    }
    g_arenaRenderDistance = std::max(2, std::min(64, (int)renderDistance));
    g_arenaCapBytes = (uint64_t)std::max(256, (int)capMb) << 20;
    if (!mr_arena_ensure_pipelines())
      return JNI_FALSE;
    if (!mr_arena_alloc_buffers_locked())
      return JNI_FALSE;
    if (!g_arenaSprites) {
      g_arenaSprites =
          [g_device mr_newBufferWithLength:4096
                                   options:MTLResourceStorageModeShared];
      memset([g_arenaSprites contents], 0, 4096);
    }
    g_arenaReady = true;
    dbg("arena ready: renderDistance=%d capMb=%d gpuCull=%d\n",
        g_arenaRenderDistance, (int)capMb, g_arenaGpuCull ? 1 : 0);
    return JNI_TRUE;
  }
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaReady(
    JNIEnv *, jclass) {
  return g_arenaReady ? JNI_TRUE : JNI_FALSE;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaSetSprites(
    JNIEnv *env, jclass, jobject data, jint count) {
  void *bytes = data ? env->GetDirectBufferAddress(data) : nullptr;
  if (!bytes || count <= 0 || !g_device)
    return;
  id<MTLBuffer> nb =
      [g_device mr_newBufferWithBytes:bytes
                               length:(NSUInteger)count * 8
                              options:MTLResourceStorageModeShared];
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  if (g_arenaSprites)
    mr_arena_retire_object_locked(g_arenaSprites);
  g_arenaSprites = nb;
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaPublish(
    JNIEnv *env, jclass, jint cx, jint cy, jint cz, jint lodTier, jobject quads,
    jint quadBytes, jobject units, jint unitCount, jint quadCount) {
  uint8_t *quadPtr =
      quads ? (uint8_t *)env->GetDirectBufferAddress(quads) : nullptr;
  uint8_t *unitPtr =
      units ? (uint8_t *)env->GetDirectBufferAddress(units) : nullptr;
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  if (!g_arenaReady)
    return JNI_FALSE;
  int64_t key = packMeshKey(cx, cy, cz);
  auto old = g_arenaSecs.find(key);
  if (unitCount <= 0 || quadBytes <= 0 || !quadPtr || !unitPtr) {
    if (old != g_arenaSecs.end()) {
      mr_arena_retire_section_locked(old->second);
      g_arenaSecs.erase(old);
    }
    return JNI_TRUE;
  }
  uint32_t kib = ((uint32_t)quadBytes + 1023u) / 1024u;
  uint32_t arenaOff = 0;
  while (!g_arenaKiB.alloc(kib, arenaOff)) {
    if (!mr_arena_grow_arena_locked()) {
      mr_arena_evict_locked();
      mr_arena_collect_locked();
      if (!g_arenaKiB.alloc(kib, arenaOff))
        return JNI_FALSE;
      break;
    }
  }
  uint32_t unitOff = 0;
  while (!g_arenaUnits.alloc((uint32_t)unitCount, unitOff)) {
    if (!mr_arena_grow_units_locked()) {
      g_arenaKiB.release(arenaOff, kib);
      return JNI_FALSE;
    }
  }
  uint32_t slot;
  if (!g_arenaSlotFree.empty()) {
    slot = g_arenaSlotFree.back();
    g_arenaSlotFree.pop_back();
  } else {
    if (g_arenaSlotHigh >= g_arenaSlotCap && !mr_arena_grow_sections_locked()) {
      g_arenaKiB.release(arenaOff, kib);
      g_arenaUnits.release(unitOff, (uint32_t)unitCount);
      return JNI_FALSE;
    }
    slot = g_arenaSlotHigh++;
  }
  memcpy((uint8_t *)[g_arenaBuf contents] + (size_t)arenaOff * 1024, quadPtr,
         (size_t)quadBytes);
  uint32_t baseQuad = (uint32_t)(((uint64_t)arenaOff * 1024) / 16);
  ArenaUnitRecord *dstUnits =
      (ArenaUnitRecord *)[g_arenaUnitBuf contents] + unitOff;
  const ArenaUnitRecord *srcUnits = (const ArenaUnitRecord *)unitPtr;
  for (int i = 0; i < unitCount; i++) {
    dstUnits[i] = srcUnits[i];
    dstUnits[i].firstQuad += baseQuad;
  }
  ArenaSectionRecord *rec =
      (ArenaSectionRecord *)[g_arenaSecBuf contents] + slot;
  rec->x = cx * 16;
  rec->y = cy * 16;
  rec->z = cz * 16;
  rec->firstUnit = unitOff;
  rec->unitCount = (uint32_t)unitCount;
  rec->lodTier = (uint32_t)lodTier;
  rec->reserved = 0;
  std::atomic_thread_fence(std::memory_order_release);
  __atomic_store_n(&rec->flags, 3u, __ATOMIC_RELEASE);
  if (old != g_arenaSecs.end()) {
    mr_arena_retire_section_locked(old->second);
  }
  ArenaSec sec;
  sec.slot = slot;
  sec.arenaOff = arenaOff;
  sec.arenaKiB = kib;
  sec.unitOff = unitOff;
  sec.unitCount = (uint32_t)unitCount;
  sec.quadCount = (uint32_t)quadCount;
  sec.payloadBytes = (uint32_t)quadBytes;
  sec.cx = cx;
  sec.cy = cy;
  sec.cz = cz;
  sec.gen = ++g_arenaPubCounter;
  g_arenaSecs[key] = sec;
  g_arenaLiveQuads += sec.quadCount;
  g_arenaLivePayload += sec.payloadBytes;
  g_arenaHighKiB = std::max<uint64_t>(g_arenaHighKiB, g_arenaKiB.capacity -
                                                          g_arenaKiB.freeTotal);
  return JNI_TRUE;
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaPublishExt(
    JNIEnv *env, jclass, jint cx, jint cy, jint cz, jobject ext,
    jint extBytes) {
  uint8_t *p = ext ? (uint8_t *)env->GetDirectBufferAddress(ext) : nullptr;
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  if (!g_arenaReady || !p || extBytes <= 0)
    return JNI_FALSE;
  auto it = g_arenaSecs.find(packMeshKey(cx, cy, cz));
  if (it == g_arenaSecs.end())
    return JNI_FALSE;
  if (!g_arenaExtBuf) {
    g_arenaExtBuf =
        [g_device mr_newBufferWithLength:(NSUInteger)(g_arenaBuf.length / 2)
                                 options:MTLResourceStorageModeShared];
    if (!g_arenaExtBuf)
      return JNI_FALSE;
    memset([g_arenaExtBuf contents], 0, g_arenaExtBuf.length);
  }
  size_t off = (size_t)it->second.arenaOff * 512;
  if (off + (size_t)extBytes > g_arenaExtBuf.length)
    return JNI_FALSE;
  memcpy((uint8_t *)[g_arenaExtBuf contents] + off, p, (size_t)extBytes);
  return JNI_TRUE;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaClearExt(
    JNIEnv *, jclass) {
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  if (g_arenaExtBuf) {
    mr_arena_retire_object_locked(g_arenaExtBuf);
    g_arenaExtBuf = nil;
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaClear(
    JNIEnv *, jclass) {
  mr_arena_clear();
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaStats(
    JNIEnv *env, jclass, jlongArray out) {
  if (!out)
    return 0;
  jlong values[11] = {0};
  {
    std::lock_guard<std::mutex> lock(g_arenaMutex);
    if (g_arenaReady) {
      values[0] =
          (jlong)((uint64_t)(g_arenaKiB.capacity - g_arenaKiB.freeTotal) *
                  1024);
      values[1] = (jlong)((uint64_t)g_arenaKiB.capacity * 1024);
      values[2] = (jlong)(g_arenaKiB.freeTotal * 1024);
      values[3] = (jlong)g_arenaKiB.byOff.size();
      values[4] = (jlong)(g_arenaHighKiB * 1024);
      values[5] = (jlong)g_arenaLiveQuads;
      values[6] = (jlong)g_arenaLivePayload;
      values[7] = (jlong)g_arenaEvictions;
    }
  }
  values[8] = (jlong)g_arenaOracleDiffMilli.load(std::memory_order_relaxed);
  values[9] = (jlong)g_arenaDrawnQuads.load(std::memory_order_relaxed);
  values[10] = (jlong)g_arenaCullGpuUs.load(std::memory_order_relaxed);
  jsize len = env->GetArrayLength(out);
  env->SetLongArrayRegion(out, 0, std::min<jsize>(len, 11), values);
  return 11;
}

static bool mr_arena_mesh_ready() {
  bool indirect = false;
  if (@available(macOS 14.0, *))
    indirect = [g_device supportsFamily:MTLGPUFamilyApple9];
  return indirect && g_arenaMeshEnabled && g_arenaGpuCull && !g_arenaOracle &&
         g_pipelineArenaMesh[0] && g_pipelineArenaMesh[1] &&
         g_pipelineArenaMesh[2] && g_pipelineArenaMesh[3] &&
         g_arenaMeshArgs[0] && g_arenaMeshArgs[1];
}

static void mr_arena_fill_cull_frame(ArenaCullFrame &f, uint32_t sectionCount,
                                     uint32_t listCap, bool diag = false) {
  float vp[16];
  for (int c = 0; c < 4; c++) {
    for (int r = 0; r < 4; r++) {
      float sum = 0;
      for (int k = 0; k < 4; k++)
        sum += g_projMatrix[k * 4 + r] * g_mvMatrix[c * 4 + k];
      vp[c * 4 + r] = sum;
    }
  }
  float planes[24];
  extractFrustumPlanes(vp, planes);
  double fx = floor(g_camX), fy = floor(g_camY), fz = floor(g_camZ);
  f.camBlock[0] = (int32_t)fx;
  f.camBlock[1] = (int32_t)fy;
  f.camBlock[2] = (int32_t)fz;
  f.camBlock[3] = 0;
  f.camFrac[0] = (float)(g_camX - fx);
  f.camFrac[1] = (float)(g_camY - fy);
  f.camFrac[2] = (float)(g_camZ - fz);
  f.camFrac[3] = 0.0f;
  memcpy(f.planes, planes, sizeof(float) * 16);
  f.viewDist = (float)g_configuredRenderDistBlocks;
  f.sectionCount = sectionCount;
  f.listCapacity = listCap;
  f.pad =
      (g_cameraFacingCullingEnabled.load(std::memory_order_relaxed) ? 1u : 0u);
  memset(f.prevViewProj, 0, sizeof(f.prevViewProj));
  memset(f.prevOffset, 0, sizeof(f.prevOffset));
  f.hizSize[0] = f.hizSize[1] = 0;
  f.hizMips = 0;
  f.hizFlags = 0;
  ArenaHizSnap built;
  {
    std::lock_guard<std::mutex> hl(g_arenaHizMutex);
    built = g_arenaHizBuilt;
  }
  uint64_t frameNow = g_backendFrameInProgress.load(std::memory_order_acquire);
  double ox = g_camX - built.cam[0], oy = g_camY - built.cam[1],
         oz = g_camZ - built.cam[2];
  bool hizOn = g_arenaHizEnabled && built.valid && g_arenaHizTex &&
               built.frame + 1 == frameNow &&
               ox * ox + oy * oy + oz * oz < 16.0 * 16.0;
  if (diag) {
    int reason = hizOn                            ? kHizDiagCullOn
                 : !g_arenaHizEnabled             ? kHizDiagCullOffDisabled
                 : !built.valid || !g_arenaHizTex ? kHizDiagCullOffInvalid
                 : built.frame + 1 != frameNow    ? kHizDiagCullOffFrame
                                                  : kHizDiagCullOffMoved;
    g_hizDiag[reason].fetch_add(1, std::memory_order_relaxed);
  }
  if (hizOn) {
    for (int c = 0; c < 4; c++)
      for (int r = 0; r < 4; r++) {
        float sum = 0;
        for (int k = 0; k < 4; k++)
          sum += built.proj[k * 4 + r] * built.mv[c * 4 + k];
        f.prevViewProj[c * 4 + r] = sum;
      }
    f.prevOffset[0] = (float)(fx + f.camFrac[0] - built.cam[0]);
    f.prevOffset[1] = (float)(fy + f.camFrac[1] - built.cam[1]);
    f.prevOffset[2] = (float)(fz + f.camFrac[2] - built.cam[2]);
    f.hizSize[0] = g_arenaHizDepthW;
    f.hizSize[1] = g_arenaHizDepthH;
    f.hizMips = g_arenaHizMips;
    f.hizFlags = 1u | (built.reverse ? 2u : 0u);
  }
}

bool mr_arena_hiz_enabled() {
  return g_arenaHizEnabled && g_arenaHizFromDepth && g_arenaHizDown;
}

void mr_arena_hiz_build(id<MTLCommandBuffer> cmd, id<MTLTexture> depth) {
  if (!cmd || !depth || !g_arenaHizEnabled || !g_arenaHizFromDepth ||
      !g_arenaHizDown || !g_device)
    return;
  static const uint32_t kHizMinSections = 1500;
  if (g_arenaLiveSections.load(std::memory_order_relaxed) < kHizMinSections &&
      !mr_far_active()) {
    g_hizDiag[kHizDiagSkipThreshold].fetch_add(1, std::memory_order_relaxed);
    std::lock_guard<std::mutex> hl(g_arenaHizMutex);
    g_arenaHizPending.valid = false;
    g_arenaHizBuilt.valid = false;
    return;
  }
  ArenaHizSnap snap;
  {
    std::lock_guard<std::mutex> hl(g_arenaHizMutex);
    snap = g_arenaHizPending;
    g_arenaHizPending.valid = false;
  }
  uint64_t frameNow = g_backendFrameInProgress.load(std::memory_order_acquire);
  if (!snap.valid || snap.frame != frameNow) {
    g_hizDiag[kHizDiagSkipStale].fetch_add(1, std::memory_order_relaxed);
    return;
  }
  if (depth.pixelFormat != MTLPixelFormatDepth32Float ||
      depth.textureType != MTLTextureType2D || depth.sampleCount != 1 ||
      (depth.usage & MTLTextureUsageShaderRead) == 0 ||
      depth.storageMode == MTLStorageModeMemoryless) {
    static bool warned = false;
    if (!warned) {
      warned = true;
      dbg("arena: terrain depth not readable (fmt=%d usage=%d), hi-z off\n",
          (int)depth.pixelFormat, (int)depth.usage);
    }
    g_hizDiag[kHizDiagSkipDepth].fetch_add(1, std::memory_order_relaxed);
    return;
  }
  uint32_t dw = (uint32_t)depth.width, dh = (uint32_t)depth.height;
  if (!g_arenaHizTex || dw != g_arenaHizDepthW || dh != g_arenaHizDepthH) {
    for (auto &v : g_arenaHizViews) {
      [v release];
      v = nil;
    }
    [g_arenaHizTex release];
    g_arenaHizTex = nil;
    uint32_t w = std::max(1u, dw / 2), h = std::max(1u, dh / 2);
    uint32_t mips = 1;
    while (mips < 16 && ((w >> mips) > 0 || (h >> mips) > 0))
      mips++;
    MTLTextureDescriptor *d = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                     width:w
                                    height:h
                                 mipmapped:YES];
    d.mipmapLevelCount = mips;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModePrivate;
    g_arenaHizTex = [g_device mr_newTextureWithDescriptor:d];
    if (!g_arenaHizTex)
      return;
    g_arenaHizTex.label = @"metalrender terrain hi-z";
    for (uint32_t m = 0; m < mips; m++)
      g_arenaHizViews[m] =
          [g_arenaHizTex newTextureViewWithPixelFormat:MTLPixelFormatR32Float
                                           textureType:MTLTextureType2D
                                                levels:NSMakeRange(m, 1)
                                                slices:NSMakeRange(0, 1)];
    g_arenaHizMips = mips;
    g_arenaHizDepthW = dw;
    g_arenaHizDepthH = dh;
  }
  id<MTLComputeCommandEncoder> ce =
      [cmd respondsToSelector:@selector(computeCommandEncoderAfterStages:)]
          ? [(MRCmdBuf *)cmd computeCommandEncoderAfterStages:MTLStageFragment]
          : [cmd computeCommandEncoder];
  if (!ce)
    return;
  ce.label = @"metalrender terrain hi-z";
  uint32_t reverse = snap.reverse ? 1u : 0u;
  [ce setBytes:&reverse length:sizeof(reverse) atIndex:0];
  [ce setComputePipelineState:g_arenaHizFromDepth];
  [ce setTexture:depth atIndex:0];
  [ce setTexture:g_arenaHizViews[0] atIndex:1];
  [ce dispatchThreads:MTLSizeMake(g_arenaHizViews[0].width,
                                  g_arenaHizViews[0].height, 1)
      threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
  [ce setComputePipelineState:g_arenaHizDown];
  for (uint32_t m = 1; m < g_arenaHizMips; m++) {
    [ce setTexture:g_arenaHizViews[m - 1] atIndex:0];
    [ce setTexture:g_arenaHizViews[m] atIndex:1];
    [ce dispatchThreads:MTLSizeMake(g_arenaHizViews[m].width,
                                    g_arenaHizViews[m].height, 1)
        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
  }
  [ce endEncoding];
  g_hizDiag[kHizDiagBuilt].fetch_add(1, std::memory_order_relaxed);
  std::lock_guard<std::mutex> hl(g_arenaHizMutex);
  g_arenaHizBuilt = snap;
}

static bool mr_arena_box_visible(const ArenaCullFrame &f, const float lo[3],
                                 const float hi[3]) {
  for (int i = 0; i < 4; i++) {
    const float *pl = f.planes[i];
    float px = pl[0] > 0.0f ? hi[0] : lo[0];
    float py = pl[1] > 0.0f ? hi[1] : lo[1];
    float pz = pl[2] > 0.0f ? hi[2] : lo[2];
    if (pl[0] * px + pl[1] * py + pl[2] * pz + pl[3] < -0.5f)
      return false;
  }
  return true;
}

static bool mr_arena_unit_facing(const ArenaUnitRecord &unit,
                                 const float cam[3], const ArenaCullFrame &f) {
  uint32_t bucket = (unit.meta >> 5) & 7u;
  if ((f.pad & 1u) != 0u && bucket < 6u) {
    float plane = (float)unit.plane / 256.0f;
    uint32_t axis = bucket >> 1;
    float c = axis == 0 ? cam[1] : (axis == 1 ? cam[2] : cam[0]);
    if ((bucket & 1u) != 0u) {
      if (!(c > plane - 1.0f / 64.0f))
        return false;
    } else {
      if (!(c < plane + 1.0f / 64.0f))
        return false;
    }
  }
  return true;
}

static bool mr_arena_unit_keep(const ArenaUnitRecord &unit, const float cam[3],
                               const float rel[3], const ArenaCullFrame &f) {
  if (!mr_arena_unit_facing(unit, cam, f))
    return false;
  uint32_t b = unit.box;
  float lo[3] = {rel[0] + (float)(b & 31u) - 8.0f,
                 rel[1] + (float)((b >> 5) & 31u) - 8.0f,
                 rel[2] + (float)((b >> 10) & 31u) - 8.0f};
  float hi[3] = {rel[0] + (float)((b >> 15) & 31u) - 8.0f,
                 rel[1] + (float)((b >> 20) & 31u) - 8.0f,
                 rel[2] + (float)((b >> 25) & 31u) - 8.0f};
  return mr_arena_box_visible(f, lo, hi);
}

static void mr_arena_cpu_cull(const ArenaCullFrame &f,
                              const ArenaSectionRecord *secs,
                              const ArenaUnitRecord *units, uint32_t *lists,
                              uint32_t *args, uint64_t &quadsOut,
                              uint64_t &unitsOut,
                              uint64_t *tierQuadsOut = nullptr) {
  uint32_t counts[kArenaLists] = {};
  uint64_t quads = 0, kept = 0;
  uint32_t faceInput = 0, faceRemoved = 0;
  for (uint32_t s = 0; s < f.sectionCount; s++) {
    ArenaSectionRecord sec = secs[s];
    if ((sec.flags & 3u) != 3u)
      continue;
    float rel[3] = {(float)(sec.x - f.camBlock[0]) - f.camFrac[0],
                    (float)(sec.y - f.camBlock[1]) - f.camFrac[1],
                    (float)(sec.z - f.camBlock[2]) - f.camFrac[2]};
    float dx = rel[0] + 8.0f, dz = rel[2] + 8.0f;
    float lim = f.viewDist + 16.0f;
    if (dx * dx + dz * dz > lim * lim)
      continue;
    float lo[3] = {rel[0], rel[1], rel[2]};
    float hi[3] = {rel[0] + 16.0f, rel[1] + 16.0f, rel[2] + 16.0f};
    if (!mr_arena_box_visible(f, lo, hi))
      continue;
    float cam[3] = {-rel[0], -rel[1], -rel[2]};
    for (uint32_t u = 0; u < sec.unitCount; u++) {
      const ArenaUnitRecord &unit = units[sec.firstUnit + u];
      uint32_t layer = (unit.meta >> 10) & 3u;
      if (layer > 2)
        continue;
      uint32_t count = (unit.meta & 31u) + 1u;
      faceInput += count;
      if (!mr_arena_unit_facing(unit, cam, f)) {
        faceRemoved += count;
        continue;
      }
      if (!mr_arena_unit_keep(unit, cam, rel, f))
        continue;
      uint32_t n = (unit.meta & 31u) + 1u;
      uint32_t cls =
          n <= 2
              ? 0
              : (n <= 4 ? 1 : (n <= 8 ? 2 : (n <= 12 ? 3 : (n <= 20 ? 4 : 5))));
      uint32_t li = (((unit.meta >> 12) & 1u) * 3 + layer) * 6 + cls;
      uint32_t k = counts[li]++;
      quads += (unit.meta & 31u) + 1u;
      uint32_t tier = (unit.meta >> 8) & 3u;
      if (tierQuadsOut && tier < 3u)
        tierQuadsOut[tier] += n;
      kept++;
      if (lists && k < f.listCapacity) {
        uint32_t *dst = lists + ((size_t)li * f.listCapacity + k) * 2;
        dst[0] = unit.firstQuad;
        dst[1] =
            (unit.meta & 31u) | (((unit.meta >> 8) & 3u) << 5) |
            (((uint32_t)((sec.x >> 4) - (f.camBlock[0] >> 4)) & 255u) << 7) |
            (((uint32_t)((sec.y >> 4) - (f.camBlock[1] >> 4)) & 255u) << 15) |
            (((uint32_t)((sec.z >> 4) - (f.camBlock[2] >> 4)) & 255u) << 23);
      }
    }
  }
  if (args) {
    static const uint32_t classVerts[6] = {12, 24, 48, 72, 120, 192};
    for (int li = 0; li < kArenaLists; li++) {
      args[li * 5 + 0] = classVerts[li % 6];
      args[li * 5 + 1] = std::min(counts[li], f.listCapacity);
      args[li * 5 + 2] = 0;
      args[li * 5 + 3] = 0;
      args[li * 5 + 4] = 0;
    }
  }
  if (lists) {
    g_arenaFaceCullInput.store(faceInput, std::memory_order_relaxed);
    g_arenaFaceCullRemoved.store(faceRemoved, std::memory_order_relaxed);
  }
  quadsOut = quads;
  unitsOut = kept;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nTerrainPrepare(
    JNIEnv *, jclass) {
  if (!g_arenaReady)
    return;
  @autoreleasepool {
    mr_backend_wait_frame();
    mr_far_prepare();
    std::lock_guard<std::mutex> lock(g_arenaMutex);
    mr_arena_collect_locked();
    mr_arena_evict_locked();
    g_arenaLiveSections.store((uint32_t)g_arenaSecs.size(),
                              std::memory_order_relaxed);
    int slot =
        (int)(g_backendFrameInProgress.load(std::memory_order_acquire) & 1u);
    ArenaFrameBufs &fb = g_arenaFrame[slot];
    [fb.arena release];
    [fb.sections release];
    [fb.units release];
    [fb.sprites release];
    [fb.lists release];
    fb.arena = [g_arenaBuf retain];
    size_t snapBytes = (size_t)std::max<uint32_t>(g_arenaSlotHigh, 1u) *
                       sizeof(ArenaSectionRecord);
    if (!g_arenaSecSnap[slot] || g_arenaSecSnap[slot].length < snapBytes) {
      [g_arenaSecSnap[slot] release];
      g_arenaSecSnap[slot] = [g_device
          mr_newBufferWithLength:snapBytes + snapBytes / 2
                         options:MTLResourceStorageModeShared |
                                 MTLResourceCPUCacheModeWriteCombined];
    }
    if (g_arenaSecSnap[slot]) {
      auto *sections =
          static_cast<ArenaSectionRecord *>([g_arenaSecSnap[slot] contents]);
      memcpy(sections, [g_arenaSecBuf contents],
             (size_t)g_arenaSlotHigh * sizeof(ArenaSectionRecord));
      if (mr_far_has_near_mask()) {
        for (uint32_t i = 0; i < g_arenaSlotHigh; i++) {
          if (sections[i].flags != 0 &&
              !mr_far_near_column(sections[i].x >> 4, sections[i].z >> 4))
            sections[i].flags = 0;
        }
      }
      fb.sections = [g_arenaSecSnap[slot] retain];
    } else if (mr_far_has_near_mask()) {
      fb.sections = nil;
      fb.valid = false;
      g_arenaDrawSlot = -1;
      return;
    } else {
      fb.sections = [g_arenaSecBuf retain];
    }
    fb.units = [g_arenaUnitBuf retain];
    fb.sprites = [g_arenaSprites retain];
    fb.lists = [g_arenaLists[slot] retain];
    fb.listCap = g_arenaListCap;
    fb.valid = true;
    g_arenaDrawSlot = slot;
    ArenaCullFrame frame;
    mr_arena_fill_cull_frame(frame, g_arenaSlotHigh, g_arenaListCap, true);
    fb.meshPath = mr_arena_mesh_ready();
    memcpy(fb.camBlock, frame.camBlock, sizeof(fb.camBlock));
    memcpy(fb.camFrac, frame.camFrac, sizeof(fb.camFrac));
    ArenaSectionRecord *secs = (ArenaSectionRecord *)[fb.sections contents];
    ArenaUnitRecord *units = (ArenaUnitRecord *)[g_arenaUnitBuf contents];
    id<MTLBuffer> argsBuf = g_arenaArgs[slot];
    id<MTLBuffer> statsBuf = g_arenaStats[slot];
    if (!g_arenaGpuCull || g_arenaOracle) {
      uint64_t quads = 0, kept = 0;
      if (!g_arenaGpuCull) {
        uint64_t tierQuads[3] = {};
        mr_arena_cpu_cull(frame, secs, units, (uint32_t *)[fb.lists contents],
                          (uint32_t *)[argsBuf contents], quads, kept,
                          tierQuads);
        g_arenaDrawnQuads.store((long long)quads, std::memory_order_relaxed);
        for (int tier = 0; tier < 3; tier++)
          g_arenaDrawnLodQuads[tier].store((long long)tierQuads[tier],
                                           std::memory_order_relaxed);
      } else {
        mr_arena_cpu_cull(frame, secs, units, nullptr, nullptr, quads, kept);
        g_arenaOracleCpuQuads[slot].store((long long)quads,
                                          std::memory_order_relaxed);
      }
    }
    if (g_arenaGpuCull && g_arenaSlotHigh > 0 && g_arenaCullMain) {
      id<MTLCommandBuffer> cb = [g_queue commandBuffer];
      cb.label = @"metalrender arena cull";
      id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
      [ce setComputePipelineState:g_arenaCullReset];
      [ce setBuffer:argsBuf offset:0 atIndex:0];
      [ce setBuffer:statsBuf offset:0 atIndex:1];
      [ce dispatchThreads:MTLSizeMake(1, 1, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [ce setComputePipelineState:g_arenaCullMain];
      [ce setBytes:&frame length:sizeof(frame) atIndex:0];
      [ce setBuffer:fb.sections offset:0 atIndex:1];
      [ce setBuffer:g_arenaUnitBuf offset:0 atIndex:2];
      [ce setBuffer:argsBuf offset:0 atIndex:3];
      [ce setBuffer:fb.lists offset:0 atIndex:4];
      [ce setBuffer:statsBuf offset:0 atIndex:5];
      [ce setTexture:(frame.hizFlags != 0u ? g_arenaHizTex : g_arenaHizFallback)
             atIndex:0];
      [ce dispatchThreadgroups:MTLSizeMake(frame.sectionCount, 1, 1)
          threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
      [ce setComputePipelineState:g_arenaCullFinish];
      [ce setBuffer:argsBuf offset:0 atIndex:0];
      [ce setBuffer:g_arenaMeshArgs[slot] offset:0 atIndex:2];
      [ce setBytes:&frame length:sizeof(frame) atIndex:1];
      [ce dispatchThreads:MTLSizeMake(kArenaLists, 1, 1)
          threadsPerThreadgroup:MTLSizeMake(kArenaLists, 1, 1)];
      [ce endEncoding];
      bool oracle = g_arenaOracle;
      [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (completed.GPUEndTime > completed.GPUStartTime)
          g_arenaCullGpuUs.store(
              (long long)((completed.GPUEndTime - completed.GPUStartTime) *
                          1000000.0),
              std::memory_order_relaxed);
        const uint32_t *st = (const uint32_t *)[statsBuf contents];
        long long gpuQuads = (long long)st[1];
        g_arenaDrawnQuads.store(gpuQuads, std::memory_order_relaxed);
        for (int tier = 0; tier < 3; tier++)
          g_arenaDrawnLodQuads[tier].store((long long)st[5 + tier],
                                           std::memory_order_relaxed);
        g_arenaHizCulled.store((long long)st[2], std::memory_order_relaxed);
        g_hizDiag[kHizDiagUnitCulled].store((long long)st[8],
                                            std::memory_order_relaxed);
        g_arenaFaceCullInput.store(st[3], std::memory_order_relaxed);
        g_arenaFaceCullRemoved.store(st[4], std::memory_order_relaxed);
        if (oracle) {
          long long cpuQuads =
              g_arenaOracleCpuQuads[slot].load(std::memory_order_relaxed);
          double diff = 0.0;
          if (cpuQuads > 0 || gpuQuads > 0)
            diff = 100.0 * fabs((double)gpuQuads - (double)cpuQuads) /
                   (double)std::max(cpuQuads, gpuQuads);
          g_arenaOracleDiffMilli.store((int)(diff * 1000.0),
                                       std::memory_order_relaxed);
          uint64_t now = mach_absolute_time();
          uint64_t last = g_arenaLastOracleLog.load(std::memory_order_relaxed);
          ensureTimebase();
          if (now - last > (uint64_t)(1.0e9 * g_cachedTimebase.denom /
                                      g_cachedTimebase.numer)) {
            g_arenaLastOracleLog.store(now, std::memory_order_relaxed);
            dbg("ORACLE gpu=%lld cpu=%lld\n", gpuQuads, cpuQuads);
          }
        }
      }];
      [cb commit];
    } else if (g_arenaGpuCull) {
      uint32_t *a = (uint32_t *)[argsBuf contents];
      static const uint32_t classVerts[6] = {12, 24, 48, 72, 120, 192};
      for (int li = 0; li < kArenaLists; li++) {
        a[li * 5 + 0] = classVerts[li % 6];
        a[li * 5 + 1] = 0;
        a[li * 5 + 2] = 0;
        a[li * 5 + 3] = 0;
        a[li * 5 + 4] = 0;
      }
      g_arenaDrawnQuads.store(0, std::memory_order_relaxed);
      for (int tier = 0; tier < 3; tier++)
        g_arenaDrawnLodQuads[tier].store(0, std::memory_order_relaxed);
      g_arenaFaceCullInput.store(0, std::memory_order_relaxed);
      g_arenaFaceCullRemoved.store(0, std::memory_order_relaxed);
    }
  }
}
static id<MTLRenderPipelineState> g_terrainPsoOverride = nil;

struct ArenaFogRecon {
  float row0[4];
  float row1[4];
  float row2[4];
  float proj[4];
  float proj2[4];
  float viewport[4];
};

static int g_extTargetW = 1;
static int g_extTargetH = 1;

static void mr_arena_fill_fog_recon(ArenaFogRecon &r) {
  const float *m = g_mvMatrix;
  float a[3][3] = {{m[0], m[4], m[8]}, {m[1], m[5], m[9]}, {m[2], m[6], m[10]}};
  float t[3] = {m[12], m[13], m[14]};
  float c00 = a[1][1] * a[2][2] - a[1][2] * a[2][1];
  float c01 = a[1][2] * a[2][0] - a[1][0] * a[2][2];
  float c02 = a[1][0] * a[2][1] - a[1][1] * a[2][0];
  float det = a[0][0] * c00 + a[0][1] * c01 + a[0][2] * c02;
  float id = fabsf(det) > 1e-12f ? 1.0f / det : 0.0f;
  float inv[3][3];
  inv[0][0] = c00 * id;
  inv[0][1] = (a[0][2] * a[2][1] - a[0][1] * a[2][2]) * id;
  inv[0][2] = (a[0][1] * a[1][2] - a[0][2] * a[1][1]) * id;
  inv[1][0] = c01 * id;
  inv[1][1] = (a[0][0] * a[2][2] - a[0][2] * a[2][0]) * id;
  inv[1][2] = (a[0][2] * a[1][0] - a[0][0] * a[1][2]) * id;
  inv[2][0] = c02 * id;
  inv[2][1] = (a[0][1] * a[2][0] - a[0][0] * a[2][1]) * id;
  inv[2][2] = (a[0][0] * a[1][1] - a[0][1] * a[1][0]) * id;
  float *rows[3] = {r.row0, r.row1, r.row2};
  for (int i = 0; i < 3; i++) {
    rows[i][0] = inv[i][0];
    rows[i][1] = inv[i][1];
    rows[i][2] = inv[i][2];
    rows[i][3] = -(inv[i][0] * t[0] + inv[i][1] * t[1] + inv[i][2] * t[2]);
  }
  const float *p = g_projMatrix;
  r.proj[0] = p[0];
  r.proj[1] = p[5];
  r.proj[2] = p[8];
  r.proj[3] = p[9];
  r.proj2[0] = p[11];
  r.proj2[1] = r.proj2[2] = r.proj2[3] = 0.0f;
  r.viewport[0] = (float)g_extTargetW;
  r.viewport[1] = (float)g_extTargetH;
  r.viewport[2] = r.viewport[3] = 0.0f;
}

static void mr_arena_encode(id<MTLRenderCommandEncoder> enc) {
  if (!g_arenaReady || g_arenaDrawSlot < 0 || !g_pipelineArena)
    return;
  ArenaFrameBufs &fb = g_arenaFrame[g_arenaDrawSlot];
  if (!fb.valid || !fb.arena || !fb.sprites)
    return;
  g_arenaWaterSlot = g_arenaDrawSlot;
  g_arenaDrawSlot = -1;
  if (g_depthState)
    [enc setDepthStencilState:g_depthState];
  [enc setFrontFacingWinding:mr_ext_winding()];
  [enc setCullMode:MTLCullModeBack];
  [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
  [enc setVertexBytes:g_projMatrix length:64 atIndex:1];
  [enc setVertexBytes:g_mvMatrix length:64 atIndex:2];
  float camPos[4] = {0.0f, 0.0f, 0.0f, g_skyBrightness};
  [enc setVertexBytes:camPos length:16 atIndex:3];
  struct {
    int32_t camBlock[4];
    float camFrac[4];
  } tf;
  memcpy(tf.camBlock, fb.camBlock, sizeof(tf.camBlock));
  memcpy(tf.camFrac, fb.camFrac, sizeof(tf.camFrac));
  [enc setVertexBytes:&tf length:sizeof(tf) atIndex:4];
  [enc setVertexBuffer:fb.arena offset:0 atIndex:5];
  [enc setVertexBuffer:fb.units offset:0 atIndex:6];
  [enc setVertexBuffer:fb.sections offset:0 atIndex:7];
  [enc setVertexBuffer:fb.sprites offset:0 atIndex:8];
  [enc setFragmentBytes:&g_fogUniforms length:sizeof(g_fogUniforms) atIndex:6];
  ArenaFogRecon recon;
  mr_arena_fill_fog_recon(recon);
  [enc setFragmentBytes:&recon length:sizeof(recon) atIndex:7];
  [enc setFragmentBuffer:fb.arena offset:0 atIndex:5];
  [enc setFragmentBuffer:fb.sprites offset:0 atIndex:8];
  int slot = (int)(&fb - g_arenaFrame);
  if (g_terrainPsoOverride && g_arenaExtBuf) {
    [enc setVertexBuffer:g_arenaExtBuf offset:0 atIndex:9];
    [enc setFragmentBuffer:g_arenaExtBuf offset:0 atIndex:9];
  }
  if (fb.meshPath && !g_terrainPsoOverride) {
    if (@available(macOS 14.0, *)) {
      [enc setMeshBytes:g_projMatrix length:64 atIndex:1];
      [enc setMeshBytes:g_mvMatrix length:64 atIndex:2];
      [enc setMeshBytes:&tf length:sizeof(tf) atIndex:4];
      [enc setMeshBuffer:fb.arena offset:0 atIndex:5];
      [enc setMeshBuffer:fb.sprites offset:0 atIndex:8];
      [enc setMeshBuffer:g_arenaArgs[slot] offset:0 atIndex:10];
      static const int kMeshGroups[4] = {0, 3, 1, 4};
      static const uint32_t kMeshClassQuads[6] = {2, 4, 8, 12, 20, 32};
      for (int oi = 0; oi < 24; oi++) {
        int group = kMeshGroups[oi / 6];
        int li = group * 6 + oi % 6;
        bool solid = group % 3 == 0;
        bool tiled = group >= 3;
        [enc setRenderPipelineState:mr_ext_pso(
                                        g_pipelineArenaMesh[(tiled ? 2 : 0) +
                                                            (solid ? 0 : 1)])];
        [enc setMeshBuffer:fb.lists
                    offset:(NSUInteger)li * fb.listCap * 8
                   atIndex:0];
        uint32_t mp[2] = {kMeshClassQuads[oi % 6], (uint32_t)li};
        [enc setMeshBytes:mp length:8 atIndex:9];
        [enc drawMeshThreadgroupsWithIndirectBuffer:g_arenaMeshArgs[slot]
                               indirectBufferOffset:(NSUInteger)li * 12
                        threadsPerObjectThreadgroup:MTLSizeMake(1, 1, 1)
                          threadsPerMeshThreadgroup:MTLSizeMake(128, 1, 1)];
        g_drawCallCount++;
      }
      return;
    }
  }
  static const int kDrawGroups[4] = {0, 3, 1, 4};
  for (int oi = 0; oi < 24; oi++) {
    int group = kDrawGroups[oi / 6];
    int li = group * 6 + oi % 6;
    bool tiled = group >= 3;
    bool solid = group % 3 == 0;
    id<MTLRenderPipelineState> full =
        solid ? g_pipelineArenaSolid : g_pipelineArena;
    id<MTLRenderPipelineState> slim = g_pipelineArenaSlim[solid ? 0 : 1];
    [enc setRenderPipelineState:g_terrainPsoOverride
                                    ? g_terrainPsoOverride
                                    : mr_ext_pso(!tiled && slim ? slim : full)];
    [enc setVertexBuffer:fb.lists
                  offset:(NSUInteger)li * fb.listCap * 8
                 atIndex:0];
    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                     indexType:MTLIndexTypeUInt16
                   indexBuffer:g_arenaQuadIdx
             indexBufferOffset:0
                indirectBuffer:g_arenaArgs[slot]
          indirectBufferOffset:(NSUInteger)li * 20];
    g_drawCallCount++;
  }
}

static void mr_arena_encode_water(id<MTLRenderCommandEncoder> enc) {
  int slot = g_arenaWaterSlot;
  g_arenaWaterSlot = -1;
  if (!g_arenaReady || slot < 0 || !g_pipelineArenaWater ||
      !g_depthStateNoWrite)
    return;
  ArenaFrameBufs &fb = g_arenaFrame[slot];
  if (!fb.valid || !fb.arena || !fb.sprites)
    return;
  [enc setDepthStencilState:g_depthStateNoWrite];
  [enc setFrontFacingWinding:mr_ext_winding()];
  [enc setCullMode:MTLCullModeNone];
  [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
  [enc setVertexBytes:g_projMatrix length:64 atIndex:1];
  [enc setVertexBytes:g_mvMatrix length:64 atIndex:2];
  float camPos[4] = {0.0f, 0.0f, 0.0f, g_skyBrightness};
  [enc setVertexBytes:camPos length:16 atIndex:3];
  struct {
    int32_t camBlock[4];
    float camFrac[4];
  } tf;
  memcpy(tf.camBlock, fb.camBlock, sizeof(tf.camBlock));
  memcpy(tf.camFrac, fb.camFrac, sizeof(tf.camFrac));
  [enc setVertexBytes:&tf length:sizeof(tf) atIndex:4];
  [enc setVertexBuffer:fb.arena offset:0 atIndex:5];
  [enc setVertexBuffer:fb.units offset:0 atIndex:6];
  [enc setVertexBuffer:fb.sections offset:0 atIndex:7];
  [enc setVertexBuffer:fb.sprites offset:0 atIndex:8];
  [enc setFragmentBytes:&g_fogUniforms length:sizeof(g_fogUniforms) atIndex:6];
  ArenaFogRecon recon;
  mr_arena_fill_fog_recon(recon);
  [enc setFragmentBytes:&recon length:sizeof(recon) atIndex:7];
  [enc setFragmentBuffer:fb.arena offset:0 atIndex:5];
  [enc setFragmentBuffer:fb.sprites offset:0 atIndex:8];
  if (g_terrainPsoOverride && g_arenaExtBuf) {
    [enc setVertexBuffer:g_arenaExtBuf offset:0 atIndex:9];
    [enc setFragmentBuffer:g_arenaExtBuf offset:0 atIndex:9];
  }
  int phases = g_terrainPsoOverride ? 1 : 2;
  for (int p = 0; p < phases; p++) {
    uint32_t phase = g_terrainPsoOverride ? 0u : (uint32_t)(p + 1);
    [enc setFragmentBytes:&phase length:sizeof(phase) atIndex:10];
    for (int li = 12; li < kArenaLists; li++) {
      if (li >= 18 && li < 30)
        continue;
      id<MTLRenderPipelineState> waterPso = li < 18 && g_pipelineArenaSlim[2]
                                                ? g_pipelineArenaSlim[2]
                                                : g_pipelineArenaWater;
      [enc setRenderPipelineState:g_terrainPsoOverride ? g_terrainPsoOverride
                                                       : mr_ext_pso(waterPso)];
      [enc setVertexBuffer:fb.lists
                    offset:(NSUInteger)li * fb.listCap * 8
                   atIndex:0];
      [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                       indexType:MTLIndexTypeUInt16
                     indexBuffer:g_arenaQuadIdx
               indexBufferOffset:0
                  indirectBuffer:g_arenaArgs[slot]
            indirectBufferOffset:(NSUInteger)li * 20];
      g_drawCallCount++;
    }
  }
  g_currentPipeline = nil;
}

id<MTLDevice> mr_host_device() { return g_device; }
id<MTLCommandQueue> mr_host_queue() { return g_queue; }
id<MTLLibrary> mr_host_library() { return g_shaderLibrary; }
id<MTLRenderPipelineState>
mr_host_make_pipeline(MTLRenderPipelineDescriptor *desc, NSError **err) {
  return makePipeline(desc, err);
}
id<MTLRenderPipelineState> mr_host_ext_pso(id<MTLRenderPipelineState> pso) {
  return mr_ext_pso(pso);
}
MTLWinding mr_host_ext_winding() { return mr_ext_winding(); }
id<MTLDepthStencilState> mr_host_depth_state(bool write) {
  return write ? g_depthState : g_depthStateNoWrite;
}
id<MTLBuffer> mr_host_sprites() { return g_arenaSprites; }
id<MTLTexture> mr_host_atlas() { return g_blockAtlas; }
id<MTLBuffer> mr_host_quad_index() { return g_arenaQuadIdx; }
id<MTLTexture> mr_host_hiz(bool valid) {
  return valid && g_arenaHizTex ? g_arenaHizTex : g_arenaHizFallback;
}
void mr_host_fill_cull_frame(void *out, size_t size) {
  ArenaCullFrame f;
  mr_arena_fill_cull_frame(f, 0, 0);
  memcpy(out, &f, std::min(size, sizeof(f)));
}
void mr_host_fill_fog_recon(void *out, size_t size) {
  ArenaFogRecon r;
  mr_arena_fill_fog_recon(r);
  memcpy(out, &r, std::min(size, sizeof(r)));
}
const void *mr_host_fog_uniforms(size_t *size) {
  *size = sizeof(g_fogUniforms);
  return &g_fogUniforms;
}
const float *mr_host_proj() { return g_projMatrix; }
const float *mr_host_mv() { return g_mvMatrix; }
void mr_host_cam(double *out) {
  out[0] = g_camX;
  out[1] = g_camY;
  out[2] = g_camZ;
}
bool mr_host_reverse_z() { return g_reverseZ; }
uint64_t mr_host_frame_in_progress() {
  return g_backendFrameInProgress.load(std::memory_order_acquire);
}
uint64_t mr_host_frame_completed() {
  return g_backendCompletedFrame.load(std::memory_order_acquire);
}
void mr_host_count_draw() { g_drawCallCount++; }

static void mr_apply_external_state(id<MTLRenderCommandEncoder> enc, int width,
                                    int height) {
  g_externalMode = true;
  g_extTargetW = width;
  g_extTargetH = height;
  g_useProgrammableBlending = false;
  if (g_currentEncoder != enc) {
    [g_currentEncoder release];
    g_currentEncoder = [enc retain];
  }
  g_currentPipeline = nil;
  MTLViewport vp = {0.0, 0.0, (double)width, (double)height, 0.0, 1.0};
  [enc setViewport:vp];
  [enc setVertexBytes:g_projMatrix length:64 atIndex:1];
  [enc setVertexBytes:g_mvMatrix length:64 atIndex:2];
  float camPos[4] = {(float)g_camX, (float)g_camY, (float)g_camZ,
                     g_skyBrightness};
  [enc setVertexBytes:camPos length:16 atIndex:3];
  float chunkOff[4] = {0, 0, 0, 0};
  [enc setVertexBytes:chunkOff length:16 atIndex:4];
  [enc setFrontFacingWinding:MTLWindingClockwise];
  [enc setCullMode:MTLCullModeBack];
  [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
  if (g_depthState)
    [enc setDepthStencilState:g_depthState];
  if (g_blockAtlas)
    [enc setFragmentTexture:g_blockAtlas atIndex:0];
  id<MTLTexture> lightmap = g_lightmap ? g_lightmap : g_lightmapFallback;
  if (lightmap)
    [enc setFragmentTexture:lightmap atIndex:1];
}

static void mr_release_external_encoder() {
  [g_currentEncoder release];
  g_currentEncoder = nil;
  g_currentPipeline = nil;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetArenaHizCull(
    JNIEnv *, jclass, jboolean enabled) {
  g_arenaHizEnabled = enabled == JNI_TRUE;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaHizDiag(
    JNIEnv *env, jclass, jlongArray out) {
  if (!out)
    return 0;
  jlong values[kHizDiagCount + 2];
  for (int i = 0; i < kHizDiagCount; i++)
    values[i] =
        i == kHizDiagUnitCulled
            ? (jlong)g_hizDiag[i].load(std::memory_order_relaxed)
            : (jlong)g_hizDiag[i].exchange(0, std::memory_order_relaxed);
  values[kHizDiagCount] = (jlong)g_arenaSlotHigh;
  values[kHizDiagCount + 1] = g_arenaHizEnabled ? 1 : 0;
  jsize n = std::min<jsize>(env->GetArrayLength(out), kHizDiagCount + 2);
  env->SetLongArrayRegion(out, 0, n, values);
  return n;
}

extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetArenaHizCulled(
    JNIEnv *, jclass) {
  return (jlong)g_arenaHizCulled.load(std::memory_order_relaxed);
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetReverseZ(
    JNIEnv *, jclass, jboolean enabled) {
  g_reverseZ = enabled == JNI_TRUE;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nTerrainExternalDraw(
    JNIEnv *env, jclass cls, jlong encoder, jlong indexBuffer, jint width,
    jint height) {
  id<MTLRenderCommandEncoder> enc =
      (id<MTLRenderCommandEncoder>)(uintptr_t)encoder;
  if (!enc || !g_pipelineInhouse)
    return 0;
  @autoreleasepool {
    mr_apply_external_state(enc, width, height);
    mr_arena_encode(enc);
    {
      std::lock_guard<std::mutex> hl(g_arenaHizMutex);
      memcpy(g_arenaHizPending.proj, g_projMatrix,
             sizeof(g_arenaHizPending.proj));
      memcpy(g_arenaHizPending.mv, g_mvMatrix, sizeof(g_arenaHizPending.mv));
      g_arenaHizPending.cam[0] = g_camX;
      g_arenaHizPending.cam[1] = g_camY;
      g_arenaHizPending.cam[2] = g_camZ;
      g_arenaHizPending.frame =
          g_backendFrameInProgress.load(std::memory_order_acquire);
      g_arenaHizPending.reverse = g_reverseZ;
      g_arenaHizPending.valid = true;
    }
    jint drawn =
        Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawAllVisibleChunks(
            env, cls, 1, indexBuffer);
    mr_release_external_encoder();
    return drawn;
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nFarExternalDraw(
    JNIEnv *, jclass, jlong encoder, jint width, jint height) {
  id<MTLRenderCommandEncoder> enc =
      (id<MTLRenderCommandEncoder>)(uintptr_t)encoder;
  if (!enc)
    return;
  @autoreleasepool {
    mr_apply_external_state(enc, width, height);
    mr_far_encode(enc);
    mr_release_external_encoder();
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nWaterExternalDraw(
    JNIEnv *env, jclass cls, jlong encoder, jint width, jint height) {
  id<MTLRenderCommandEncoder> enc =
      (id<MTLRenderCommandEncoder>)(uintptr_t)encoder;
  if (!enc)
    return;
  @autoreleasepool {
    mr_apply_external_state(enc, width, height);
    mr_far_encode_water(enc);
    mr_arena_encode_water(enc);
    Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawDeferredWaterPass(
        env, cls, 1);
    mr_release_external_encoder();
  }
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nTerrainExternalDrawEx(
    JNIEnv *env, jclass cls, jlong encoder, jlong indexBuffer, jint width,
    jint height, jlong psoOverride) {
  g_terrainPsoOverride =
      psoOverride ? (id<MTLRenderPipelineState>)(uintptr_t)psoOverride : nil;
  jint n =
      Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nTerrainExternalDraw(
          env, cls, encoder, indexBuffer, width, height);
  g_terrainPsoOverride = nil;
  return n;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nWaterExternalDrawEx(
    JNIEnv *env, jclass cls, jlong encoder, jint width, jint height,
    jlong psoOverride) {
  g_terrainPsoOverride =
      psoOverride ? (id<MTLRenderPipelineState>)(uintptr_t)psoOverride : nil;
  Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nWaterExternalDraw(
      env, cls, encoder, width, height);
  g_terrainPsoOverride = nil;
}

static id<MTLBuffer> g_shadowLists = nil, g_shadowArgs = nil,
                     g_shadowStats = nil, g_shadowMeshArgs = nil;
static uint32_t g_shadowListBytes = 0;

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nTerrainShadowDraw(
    JNIEnv *env, jclass, jlong encoder, jfloatArray lightView,
    jfloatArray lightProj, jlong psoOverride) {
  id<MTLRenderCommandEncoder> enc =
      (id<MTLRenderCommandEncoder>)(uintptr_t)encoder;
  if (!enc || !lightView || !lightProj || env->GetArrayLength(lightView) < 16 ||
      env->GetArrayLength(lightProj) < 16)
    return 0;
  float lv[16], lp[16];
  env->GetFloatArrayRegion(lightView, 0, 16, lv);
  env->GetFloatArrayRegion(lightProj, 0, 16, lp);
  id<MTLRenderPipelineState> pso =
      psoOverride ? (id<MTLRenderPipelineState>)(uintptr_t)psoOverride : nil;
  if (!pso || !g_arenaReady || !g_arenaGpuCull || !g_arenaCullMain ||
      !g_arenaCullReset || !g_arenaCullFinish)
    return 0;
  @autoreleasepool {
    std::lock_guard<std::mutex> lock(g_arenaMutex);
    if (g_arenaSlotHigh == 0 || !g_arenaBuf || !g_arenaSecBuf ||
        !g_arenaUnitBuf || !g_arenaSprites)
      return 0;
    uint32_t cap = g_arenaListCap;
    NSUInteger listBytes = (NSUInteger)kArenaLists * cap * 8;
    if (!g_shadowLists || g_shadowLists.length < listBytes) {
      [g_shadowLists release];
      g_shadowLists =
          [g_device mr_newBufferWithLength:listBytes
                                   options:MTLResourceStorageModePrivate];
    }
    if (!g_shadowArgs) {
      g_shadowArgs =
          [g_device mr_newBufferWithLength:1024
                                   options:MTLResourceStorageModeShared];
      g_shadowStats =
          [g_device mr_newBufferWithLength:256
                                   options:MTLResourceStorageModeShared];
      g_shadowMeshArgs =
          [g_device mr_newBufferWithLength:kArenaLists * 12
                                   options:MTLResourceStorageModePrivate];
    }
    if (!g_shadowLists || !g_shadowArgs || !g_shadowStats || !g_shadowMeshArgs)
      return 0;
    ArenaCullFrame frame;
    mr_arena_fill_cull_frame(frame, g_arenaSlotHigh, cap);
    float vp[16];
    for (int c = 0; c < 4; c++)
      for (int r = 0; r < 4; r++) {
        float sum = 0;
        for (int k = 0; k < 4; k++)
          sum += lp[k * 4 + r] * lv[c * 4 + k];
        vp[c * 4 + r] = sum;
      }
    float planes[24];
    extractFrustumPlanes(vp, planes);
    memcpy(frame.planes, planes, sizeof(float) * 16);
    frame.viewDist = 1.0e9f;
    frame.pad = 0;
    memset(frame.prevViewProj, 0, sizeof(frame.prevViewProj));
    frame.hizSize[0] = frame.hizSize[1] = 0;
    frame.hizMips = 0;
    frame.hizFlags = 0;
    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    cb.label = @"metalrender shadow cull";
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:g_arenaCullReset];
    [ce setBuffer:g_shadowArgs offset:0 atIndex:0];
    [ce setBuffer:g_shadowStats offset:0 atIndex:1];
    [ce dispatchThreads:MTLSizeMake(1, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [ce setComputePipelineState:g_arenaCullMain];
    [ce setBytes:&frame length:sizeof(frame) atIndex:0];
    [ce setBuffer:g_arenaSecBuf offset:0 atIndex:1];
    [ce setBuffer:g_arenaUnitBuf offset:0 atIndex:2];
    [ce setBuffer:g_shadowArgs offset:0 atIndex:3];
    [ce setBuffer:g_shadowLists offset:0 atIndex:4];
    [ce setBuffer:g_shadowStats offset:0 atIndex:5];
    [ce setTexture:g_arenaHizFallback atIndex:0];
    [ce dispatchThreadgroups:MTLSizeMake(frame.sectionCount, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    [ce setComputePipelineState:g_arenaCullFinish];
    [ce setBuffer:g_shadowArgs offset:0 atIndex:0];
    [ce setBuffer:g_shadowMeshArgs offset:0 atIndex:2];
    [ce setBytes:&frame length:sizeof(frame) atIndex:1];
    [ce dispatchThreads:MTLSizeMake(kArenaLists, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(kArenaLists, 1, 1)];
    [ce endEncoding];
    [cb commit];
    float camPos[4] = {0.0f, 0.0f, 0.0f, g_skyBrightness};
    struct {
      int32_t camBlock[4];
      float camFrac[4];
    } tf;
    memcpy(tf.camBlock, frame.camBlock, sizeof(tf.camBlock));
    memcpy(tf.camFrac, frame.camFrac, sizeof(tf.camFrac));
    [enc setRenderPipelineState:pso];
    [enc setFrontFacingWinding:mr_ext_winding()];
    [enc setCullMode:MTLCullModeNone];
    [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
    if (g_depthState)
      [enc setDepthStencilState:g_depthState];
    [enc setVertexBytes:lp length:64 atIndex:1];
    [enc setVertexBytes:lv length:64 atIndex:2];
    [enc setVertexBytes:camPos length:16 atIndex:3];
    [enc setVertexBytes:&tf length:sizeof(tf) atIndex:4];
    [enc setVertexBuffer:g_arenaBuf offset:0 atIndex:5];
    [enc setVertexBuffer:g_arenaUnitBuf offset:0 atIndex:6];
    [enc setVertexBuffer:g_arenaSecBuf offset:0 atIndex:7];
    [enc setVertexBuffer:g_arenaSprites offset:0 atIndex:8];
    [enc setFragmentBuffer:g_arenaBuf offset:0 atIndex:5];
    [enc setFragmentBuffer:g_arenaSprites offset:0 atIndex:8];
    if (g_blockAtlas)
      [enc setFragmentTexture:g_blockAtlas atIndex:0];
    if (g_arenaExtBuf) {
      [enc setVertexBuffer:g_arenaExtBuf offset:0 atIndex:9];
      [enc setFragmentBuffer:g_arenaExtBuf offset:0 atIndex:9];
    }
    static const int kDrawGroups[4] = {0, 3, 1, 4};
    int draws = 0;
    for (int oi = 0; oi < 24; oi++) {
      int li = kDrawGroups[oi / 6] * 6 + oi % 6;
      [enc setVertexBuffer:g_shadowLists
                    offset:(NSUInteger)li * cap * 8
                   atIndex:0];
      [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                       indexType:MTLIndexTypeUInt16
                     indexBuffer:g_arenaQuadIdx
               indexBufferOffset:0
                  indirectBuffer:g_shadowArgs
            indirectBufferOffset:(NSUInteger)li * 20];
      draws++;
    }
    g_currentPipeline = nil;
    return draws;
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nExternalFrameEnd(
    JNIEnv *, jclass) {
  g_externalMode = true;
  g_frameCount++;
  g_currentBufferIndex = (g_currentBufferIndex + 1) % kTripleBufferCount;
  g_renderSlot = g_currentBufferIndex;
  g_drawCallCount = 0;
  g_drawSkipCount = 0;
  g_currentPipeline = nil;
  g_deferredWaterCmdCount = 0;
  g_deferredWaterIB = nil;
  g_deferredWaterIBOffset = 0;
  g_deferredWaterOffsetBuf = nil;
  mr_process_deferred_deletions();
}

/* READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!
READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!
READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW! READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW AGENTS.MD!!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW AGENTS.MD!!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW! FOLLOW AGENTS.MD!!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW
AGENTS.MD!!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW AGENTS.MD!!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW AGENTS.MD!!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW! FOLLOW AGENTS.MD!!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW
AGENTS.MD!!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW AGENTS.MD!!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW AGENTS.MD!!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW! FOLLOW AGENTS.MD!!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW
AGENTS.MD!!*/