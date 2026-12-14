// webp-encode: writes a lossy WebP from raw RGBA pixels.
//
//   webp-encode <in.rgba> <width> <height> <quality 0-100> <method 0-6> <out.webp> [premultiplied]
//
// Imager decodes the source with ImageIO into 8-bit sRGB RGBA and hands the buffer over, as it does
// for avif-encode; libwebp does the encoding. ImageIO on macOS reads WebP but cannot write it, so the
// encoder is bundled. Method is libwebp's effort setting: 0 is fastest, 6 slowest and smallest.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "webp/encode.h"

int main(int argc, char **argv) {
    if (argc < 7) {
        fprintf(stderr, "usage: webp-encode <in.rgba> <width> <height> <quality> <method> <out.webp> [premultiplied]\n");
        return 2;
    }
    const char *inPath = argv[1];
    int width = atoi(argv[2]), height = atoi(argv[3]);
    int quality = atoi(argv[4]), method = atoi(argv[5]);
    const char *outPath = argv[6];
    int premultiplied = argc > 7 && strcmp(argv[7], "premultiplied") == 0;
    if (width <= 0 || height <= 0) { fprintf(stderr, "bad dimensions\n"); return 2; }
    if (width > WEBP_MAX_DIMENSION || height > WEBP_MAX_DIMENSION) {
        fprintf(stderr, "WebP is limited to %d px on a side (image is %dx%d)\n", WEBP_MAX_DIMENSION, width, height);
        return 1;
    }
    if (quality < 0) quality = 0;
    if (quality > 100) quality = 100;
    if (method < 0) method = 0;
    if (method > 6) method = 6;

    size_t bytes = (size_t)width * (size_t)height * 4;
    unsigned char *pixels = malloc(bytes);
    if (!pixels) { fprintf(stderr, "out of memory\n"); return 1; }
    FILE *in = fopen(inPath, "rb");
    if (!in || fread(pixels, 1, bytes, in) != bytes) { fprintf(stderr, "could not read %zu bytes of RGBA\n", bytes); return 1; }
    fclose(in);

    // Does the image use its alpha channel at all? If not, write an opaque file.
    int hasAlpha = 0;
    for (size_t i = 3; i < bytes; i += 4) { if (pixels[i] != 255) { hasAlpha = 1; break; } }

    // libwebp wants straight (unpremultiplied) alpha; CoreGraphics hands over premultiplied pixels.
    if (hasAlpha && premultiplied) {
        for (size_t i = 0; i < bytes; i += 4) {
            unsigned a = pixels[i + 3];
            if (a == 0 || a == 255) continue;
            for (int c = 0; c < 3; c++) {
                unsigned v = (pixels[i + c] * 255u + a / 2) / a;
                pixels[i + c] = (unsigned char)(v > 255 ? 255 : v);
            }
        }
    }

    WebPConfig config;
    if (!WebPConfigInit(&config)) { fprintf(stderr, "libwebp version mismatch\n"); return 1; }
    config.quality = (float)quality;
    config.method = method;
    config.thread_level = 1;
    if (!WebPValidateConfig(&config)) { fprintf(stderr, "invalid WebP settings\n"); return 1; }

    WebPPicture picture;
    if (!WebPPictureInit(&picture)) { fprintf(stderr, "libwebp version mismatch\n"); return 1; }
    picture.width = width;
    picture.height = height;
    picture.use_argb = 0;
    int imported = hasAlpha ? WebPPictureImportRGBA(&picture, pixels, width * 4)
                            : WebPPictureImportRGBX(&picture, pixels, width * 4);
    free(pixels);
    if (!imported) { fprintf(stderr, "could not import pixels\n"); return 1; }

    WebPMemoryWriter writer;
    WebPMemoryWriterInit(&writer);
    picture.writer = WebPMemoryWrite;
    picture.custom_ptr = &writer;
    if (!WebPEncode(&config, &picture)) {
        fprintf(stderr, "encode failed (libwebp error %d)\n", picture.error_code);
        WebPPictureFree(&picture);
        WebPMemoryWriterClear(&writer);
        return 1;
    }
    WebPPictureFree(&picture);

    FILE *out = fopen(outPath, "wb");
    if (!out || fwrite(writer.mem, 1, writer.size, out) != writer.size) { fprintf(stderr, "could not write %s\n", outPath); return 1; }
    fclose(out);
    fprintf(stderr, "wrote %zu bytes (%s, quality %d, method %d)\n", writer.size, hasAlpha ? "with alpha" : "opaque", quality, method);
    WebPMemoryWriterClear(&writer);
    return 0;
}
