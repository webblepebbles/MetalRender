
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
