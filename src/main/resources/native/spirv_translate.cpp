#include "spirv_translate.h"

#include "third_party/spirv_cross/spirv_msl.hpp"

#include <exception>

static bool translate(const uint32_t *words, size_t wordCount,
                      const MrSpirvOptions &opts, bool legacySlots,
                      const int *bindings, size_t bindingCount,
                      std::string &msl, std::string &error) {
  try {
    spirv_cross::CompilerMSL compiler(words, wordCount);

    spirv_cross::CompilerMSL::Options options;
    options.set_msl_version((uint32_t)opts.mslVersionMajor,
                            (uint32_t)opts.mslVersionMinor);
    options.platform = spirv_cross::CompilerMSL::Options::macOS;
    options.argument_buffers = opts.argumentBuffers;
    options.enable_decoration_binding = false;
    options.pad_fragment_output_components = true;
    if (opts.readWriteTextures) {
      options.texture_buffer_native = true;
    }
    compiler.set_msl_options(options);

    spirv_cross::CompilerGLSL::Options common = compiler.get_common_options();
    common.vertex.flip_vert_y = opts.flipVertY;
    common.vertex.fixup_clipspace = opts.fixupClipspace;
    compiler.set_common_options(common);

    spv::ExecutionModel stage = opts.stage == 0   ? spv::ExecutionModelVertex
                                : opts.stage == 2 ? spv::ExecutionModelGLCompute
                                                  : spv::ExecutionModelFragment;
    for (size_t i = 0; i + 3 < bindingCount; i += 4) {
      spirv_cross::MSLResourceBinding binding;
      binding.stage = stage;
      binding.desc_set = (uint32_t)bindings[i];
      binding.binding = (uint32_t)bindings[i + 1];
      int kind = bindings[i + 2];
      uint32_t slot = (uint32_t)bindings[i + 3];
      if (legacySlots) {
        binding.msl_buffer = slot;
        binding.msl_texture = slot;
        binding.msl_sampler = slot;
      } else if (kind == 0) {
        binding.msl_buffer = slot;
      } else if (kind == 1) {
        binding.msl_texture = slot;
        binding.msl_sampler = slot;
      } else {
        binding.msl_sampler = slot;
      }
      compiler.add_msl_resource_binding(binding);
    }

    msl = compiler.compile();
    return true;
  } catch (const std::exception &e) {
    error = e.what();
    return false;
  }
}

bool mr_spirv_to_msl_ex(const uint32_t *words, size_t wordCount,
                        const MrSpirvOptions &opts, const int *bindings,
                        size_t bindingCount, std::string &msl,
                        std::string &error) {
  return translate(words, wordCount, opts, false, bindings, bindingCount, msl,
                   error);
}

bool mr_spirv_to_msl(const uint32_t *words, size_t wordCount, bool vertexStage,
                     const int *bindings, size_t bindingCount, std::string &msl,
                     std::string &error) {
  MrSpirvOptions opts = {vertexStage ? 0 : 1, false, true, 2, 4, false, false};
  return translate(words, wordCount, opts, true, bindings, bindingCount, msl,
                   error);
}
