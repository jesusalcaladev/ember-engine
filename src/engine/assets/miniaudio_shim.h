/* The eight miniaudio symbols the asset importer uses.
 *
 * Translating all 4 MB of miniaudio.h with translate-c crashed the Zig 0.17
 * compiler during `zig build test-assets`. The implementation is still the real
 * `miniaudio_impl.c`; this header only declares the ABI. `ma_decoder` is opaque
 * to callers, so an over-sized, 16-byte-aligned byte block is a safe storage
 * slot for the real struct (which the C side defines and owns).
 */
#ifndef EMBER_MINIAUDIO_SHIM_H
#define EMBER_MINIAUDIO_SHIM_H

#include <stdint.h>

typedef int ma_result;
typedef uint64_t ma_uint64;
typedef struct ma_decoder_config ma_decoder_config;

typedef struct ma_decoder {
    _Alignas(16) unsigned char opaque[8192];
} ma_decoder;

#define MA_SUCCESS 0
#define MA_AT_END 1

ma_result ma_decoder_init_file(const char* pFilePath, const ma_decoder_config* pConfig, ma_decoder* pDecoder);
ma_result ma_decoder_uninit(ma_decoder* pDecoder);
ma_result ma_decoder_read_pcm_frames(ma_decoder* pDecoder, void* pFramesOut, ma_uint64 frameCount, ma_uint64* pFramesRead);
ma_result ma_decoder_get_length_in_pcm_frames(ma_decoder* pDecoder, ma_uint64* pLength);

#endif
