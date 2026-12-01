/* Force-included into every C and Objective-C file of the headset build
 * (see CMakeLists.txt), except SDL's own sources.
 *
 * Metal on visionOS always clips depth, and SDL asserts unless every
 * graphics pipeline says so. Two places leave it off:
 *   - the port's own pipelines, created in six files with the flag at zero;
 *   - SDL's internal blit pipelines, which follow the device default, and
 *     that default is "off" unless the device is created with the
 *     depth-clamping feature disabled.
 * So the device is created with depth clamping disabled (SDL's supported
 * switch, which flips its own default), and every pipeline the port makes
 * gets the flag set. Both describe what the hardware does anyway, so
 * nothing renders differently. */
#ifndef DIORAMA_VISIONOS_GPU_H
#define DIORAMA_VISIONOS_GPU_H

#if !defined(USING_GENERATED_CONFIG_H) && defined(__has_include)
#if __has_include(<SDL3/SDL_gpu.h>)
#include <SDL3/SDL_gpu.h>

static inline SDL_GPUGraphicsPipeline *Diorama_CreateGPUGraphicsPipeline(
    SDL_GPUDevice *device, const SDL_GPUGraphicsPipelineCreateInfo *info) {
    SDL_GPUGraphicsPipelineCreateInfo clipped = *info;
    clipped.rasterizer_state.enable_depth_clip = true;
    return SDL_CreateGPUGraphicsPipeline(device, &clipped);
}
#define SDL_CreateGPUGraphicsPipeline Diorama_CreateGPUGraphicsPipeline

static inline SDL_GPUDevice *Diorama_CreateGPUDevice(
    SDL_GPUShaderFormat formats, bool debug_mode, const char *name) {
    SDL_PropertiesID props = SDL_CreateProperties();
    if (!props) {
        return NULL;
    }
    SDL_SetBooleanProperty(props, SDL_PROP_GPU_DEVICE_CREATE_SHADERS_PRIVATE_BOOLEAN, (formats & SDL_GPU_SHADERFORMAT_PRIVATE) != 0);
    SDL_SetBooleanProperty(props, SDL_PROP_GPU_DEVICE_CREATE_SHADERS_SPIRV_BOOLEAN, (formats & SDL_GPU_SHADERFORMAT_SPIRV) != 0);
    SDL_SetBooleanProperty(props, SDL_PROP_GPU_DEVICE_CREATE_SHADERS_DXBC_BOOLEAN, (formats & SDL_GPU_SHADERFORMAT_DXBC) != 0);
    SDL_SetBooleanProperty(props, SDL_PROP_GPU_DEVICE_CREATE_SHADERS_DXIL_BOOLEAN, (formats & SDL_GPU_SHADERFORMAT_DXIL) != 0);
    SDL_SetBooleanProperty(props, SDL_PROP_GPU_DEVICE_CREATE_SHADERS_MSL_BOOLEAN, (formats & SDL_GPU_SHADERFORMAT_MSL) != 0);
    SDL_SetBooleanProperty(props, SDL_PROP_GPU_DEVICE_CREATE_SHADERS_METALLIB_BOOLEAN, (formats & SDL_GPU_SHADERFORMAT_METALLIB) != 0);
    SDL_SetBooleanProperty(props, SDL_PROP_GPU_DEVICE_CREATE_DEBUGMODE_BOOLEAN, debug_mode);
    SDL_SetBooleanProperty(props, SDL_PROP_GPU_DEVICE_CREATE_FEATURE_DEPTH_CLAMPING_BOOLEAN, false);
    if (name) {
        SDL_SetStringProperty(props, SDL_PROP_GPU_DEVICE_CREATE_NAME_STRING, name);
    }
    SDL_GPUDevice *device = SDL_CreateGPUDeviceWithProperties(props);
    SDL_DestroyProperties(props);
    return device;
}
#define SDL_CreateGPUDevice Diorama_CreateGPUDevice

#endif
#endif

#endif
