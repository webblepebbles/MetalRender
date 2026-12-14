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

#include "mr_draw.mm"
#include "mr_arena.mm"
