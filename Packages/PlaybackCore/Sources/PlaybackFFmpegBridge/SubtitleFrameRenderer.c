#include "PlaybackFFmpegBridge.h"
#include "PlaybackFFmpegBridgeInternal.h"

#include <ass/ass.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <math.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct PBSubtitlePacket {
    AVPacket *packet;
    double startSeconds;
} PBSubtitlePacket;

typedef struct PBSubtitleTextCue {
    double startSeconds;
    double durationSeconds;
    CFStringRef text;
} PBSubtitleTextCue;

typedef struct PBSubtitleBitmapEntry {
    double startSeconds;
    double endSeconds;
    uint8_t *pixels;
    PBSubtitleFrameInfo info;
    uint64_t contentHash;
} PBSubtitleBitmapEntry;

typedef struct PBSubtitlePacketIdentity {
    int64_t timestamp;
    int size;
    uint64_t checksum;
    uint8_t occupied;
} PBSubtitlePacketIdentity;

struct PBSubtitleFrameRenderer {
    enum AVCodecID codecID;
    AVCodecContext *decoder;
    PBSubtitlePacket *packets;
    size_t packetCount;
    size_t packetCapacity;
    PBSubtitleTextCue *textCues;
    size_t textCueCount;
    size_t textCueCapacity;
    size_t nextPacketIndex;
    PBSubtitleBitmapEntry *bitmapEntries;
    size_t bitmapEntryCount;
    size_t bitmapEntryCapacity;
    size_t bitmapEntryBytes;
    double lastConsumedStartSeconds;
    double coveredStartSeconds;
    int sourceWidth;
    int sourceHeight;
    ASS_Library *assLibrary;
    ASS_Renderer *assRenderer;
    ASS_Track *assTrack;
    int lastAssViewportWidth;
    int lastAssViewportHeight;
    bool assFrameCached;
    PBSubtitleFrameInfo lastAssInfo;
    uint64_t lastHash;
    uint64_t changeIdentifier;
    uint64_t decodedPacketCount;
    int lastPacketSize;
    int lastPacketHasPresentationTime;
    int lastPacketSegmentType;
    int lastPacketSegmentLength;
    int lastDecodeResult;
    int lastDecodeProduced;
    unsigned int lastSubtitleRectCount;
    unsigned int lastSubtitleFormat;
    unsigned int lastSubtitleStartDisplayTime;
    unsigned int lastSubtitleEndDisplayTime;
    bool hadFrame;
    PBFFmpegDemuxSource *demuxSource;
    uint64_t subscriptionToken;
    int streamIndex;
    AVRational streamTimeBase;
    int64_t streamStartTimestamp;
    uint64_t ingestPollCount;
    int lastQueueHasPackets;
    int lastQueueSubscribers;
    uint64_t droppedPacketCount;
    AVPacket *ingestPacket;
    AVCodecParserContext *parser;
    uint8_t *displaySet;
    size_t displaySetSize;
    size_t displaySetCapacity;
    size_t displaySetScanOffset;
    double displaySetStartSeconds;
    int64_t displaySetPTS;
    PBSubtitlePacketIdentity *ingestedPackets;
    size_t ingestedPacketCount;
    size_t ingestedPacketCapacity;
};

static const char *default_ass_header =
    "[Script Info]\n"
    "ScriptType: v4.00+\n"
    "PlayResX: 1920\n"
    "PlayResY: 1080\n"
    "ScaledBorderAndShadow: yes\n"
    "[V4+ Styles]\n"
    "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n"
    "Style: Default,Helvetica Neue,54,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,3.24,0,2,96,96,54,1\n"
    "[Events]\n"
    "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n";

static void set_error(char *buffer, size_t size, const char *message) {
    if (buffer && size > 0) snprintf(buffer, size, "%s", message);
}

static void set_av_error(char *buffer, size_t size, const char *operation, int code) {
    char detail[AV_ERROR_MAX_STRING_SIZE] = {0};
    av_strerror(code, detail, sizeof(detail));
    if (buffer && size > 0) {
        snprintf(buffer, size, "%s: %s (%d)", operation, detail, code);
    }
}

static bool is_bitmap_codec(enum AVCodecID codecID) {
    return codecID == AV_CODEC_ID_HDMV_PGS_SUBTITLE ||
        codecID == AV_CODEC_ID_DVD_SUBTITLE ||
        codecID == AV_CODEC_ID_DVB_SUBTITLE;
}

static bool is_text_codec(enum AVCodecID codecID) {
    return codecID == AV_CODEC_ID_ASS ||
        codecID == AV_CODEC_ID_SSA ||
        codecID == AV_CODEC_ID_SUBRIP ||
        codecID == AV_CODEC_ID_WEBVTT ||
        codecID == AV_CODEC_ID_MOV_TEXT;
}

static int64_t stream_start_timestamp(const AVFormatContext *format, const AVStream *stream) {
    bool accompaniesMedia = false;
    for (unsigned int index = 0; index < format->nb_streams; index++) {
        enum AVMediaType type = format->streams[index]->codecpar->codec_type;
        if (type == AVMEDIA_TYPE_VIDEO || type == AVMEDIA_TYPE_AUDIO) {
            accompaniesMedia = true;
            break;
        }
    }
    if (!accompaniesMedia) return 0;
    if (stream->start_time != AV_NOPTS_VALUE) return stream->start_time;
    if (format->start_time != AV_NOPTS_VALUE) {
        return av_rescale_q(format->start_time, AV_TIME_BASE_Q, stream->time_base);
    }
    return 0;
}

double PBSubtitleFrameRendererGetStartSeconds(PBSubtitleFrameRenderer *renderer) {
    if (!renderer || renderer->streamTimeBase.den <= 0) return -1.0;
    return (double)renderer->streamStartTimestamp * av_q2d(renderer->streamTimeBase);
}

static uint64_t fnv1a(const uint8_t *bytes, size_t count, uint64_t seed) {
    uint64_t hash = seed;
    for (size_t index = 0; index < count; index++) {
        hash ^= bytes[index];
        hash *= 1099511628211ULL;
    }
    return hash;
}

static void blend_premultiplied_bgra(uint8_t *destination, const uint8_t *source) {
    unsigned int sourceAlpha = source[3];
    unsigned int inverseAlpha = 255 - sourceAlpha;
    destination[0] = (uint8_t)(source[0] + destination[0] * inverseAlpha / 255);
    destination[1] = (uint8_t)(source[1] + destination[1] * inverseAlpha / 255);
    destination[2] = (uint8_t)(source[2] + destination[2] * inverseAlpha / 255);
    destination[3] = (uint8_t)(sourceAlpha + destination[3] * inverseAlpha / 255);
}

static const size_t PB_SUBTITLE_BITMAP_ENTRY_LIMIT = 64;
static const size_t PB_SUBTITLE_BITMAP_BYTE_LIMIT = 8 * 1024 * 1024;
static const int PB_SUBTITLE_BITMAP_DECODE_BUDGET = 24;

static void clear_bitmap_cache(PBSubtitleFrameRenderer *renderer) {
    for (size_t index = 0; index < renderer->bitmapEntryCount; index++) {
        free(renderer->bitmapEntries[index].pixels);
    }
    free(renderer->bitmapEntries);
    renderer->bitmapEntries = NULL;
    renderer->bitmapEntryCount = 0;
    renderer->bitmapEntryCapacity = 0;
    renderer->bitmapEntryBytes = 0;
    renderer->lastConsumedStartSeconds = NAN;
    renderer->coveredStartSeconds = INFINITY;
}

static void trim_bitmap_cache(PBSubtitleFrameRenderer *renderer) {
    size_t dropped = 0;
    while (renderer->bitmapEntryCount - dropped > 1 &&
           (renderer->bitmapEntryCount - dropped > PB_SUBTITLE_BITMAP_ENTRY_LIMIT ||
            renderer->bitmapEntryBytes > PB_SUBTITLE_BITMAP_BYTE_LIMIT)) {
        PBSubtitleBitmapEntry *entry = &renderer->bitmapEntries[dropped];
        if (entry->pixels) {
            renderer->bitmapEntryBytes -= (size_t)entry->info.bytesPerRow *
                (size_t)entry->info.contentHeight;
            free(entry->pixels);
            entry->pixels = NULL;
        }
        dropped++;
    }
    if (dropped == 0) return;
    memmove(
        renderer->bitmapEntries,
        renderer->bitmapEntries + dropped,
        (renderer->bitmapEntryCount - dropped) * sizeof(PBSubtitleBitmapEntry)
    );
    renderer->bitmapEntryCount -= dropped;
    renderer->coveredStartSeconds = renderer->bitmapEntries[0].startSeconds;
}

static uint64_t compute_frame_hash(const PBSubtitleFrameInfo *info, const uint8_t *pixels) {
    size_t byteCount = (size_t)info->bytesPerRow * (size_t)info->contentHeight;
    uint64_t hash = fnv1a(
        (const uint8_t *)info,
        offsetof(PBSubtitleFrameInfo, changeIdentifier),
        1469598103934665603ULL
    );
    return fnv1a(pixels, byteCount, hash);
}

static bool append_bitmap_entry(
    PBSubtitleFrameRenderer *renderer,
    uint8_t *pixels,
    PBSubtitleFrameInfo info,
    double startSeconds,
    double endSeconds
) {
    if (renderer->bitmapEntryCount >= renderer->bitmapEntryCapacity) {
        size_t nextCapacity = renderer->bitmapEntryCapacity > 0
            ? renderer->bitmapEntryCapacity * 2
            : 16;
        PBSubtitleBitmapEntry *entries = realloc(
            renderer->bitmapEntries,
            nextCapacity * sizeof(PBSubtitleBitmapEntry)
        );
        if (!entries) {
            free(pixels);
            return false;
        }
        renderer->bitmapEntries = entries;
        renderer->bitmapEntryCapacity = nextCapacity;
    }
    if (renderer->bitmapEntryCount > 0) {
        PBSubtitleBitmapEntry *previous =
            &renderer->bitmapEntries[renderer->bitmapEntryCount - 1];
        if (previous->endSeconds > startSeconds) previous->endSeconds = startSeconds;
    } else {
        renderer->coveredStartSeconds = startSeconds;
    }
    info.startSeconds = startSeconds;
    info.endSeconds = endSeconds;
    uint64_t contentHash = pixels ? compute_frame_hash(&info, pixels) : 0;
    renderer->bitmapEntries[renderer->bitmapEntryCount++] = (PBSubtitleBitmapEntry) {
        .startSeconds = startSeconds,
        .endSeconds = endSeconds,
        .pixels = pixels,
        .info = info,
        .contentHash = contentHash,
    };
    if (pixels) {
        renderer->bitmapEntryBytes += (size_t)info.bytesPerRow * (size_t)info.contentHeight;
    }
    trim_bitmap_cache(renderer);
    return true;
}

static void invalidate_bitmap_cache_from(PBSubtitleFrameRenderer *renderer, double seconds) {
    while (renderer->bitmapEntryCount > 0) {
        PBSubtitleBitmapEntry *entry =
            &renderer->bitmapEntries[renderer->bitmapEntryCount - 1];
        if (entry->endSeconds <= seconds) break;
        if (entry->pixels) {
            renderer->bitmapEntryBytes -= (size_t)entry->info.bytesPerRow *
                (size_t)entry->info.contentHeight;
            free(entry->pixels);
        }
        renderer->bitmapEntryCount--;
    }
    if (renderer->bitmapEntryCount == 0) {
        renderer->coveredStartSeconds = INFINITY;
    }
}

static double bitmap_cache_covered_end(const PBSubtitleFrameRenderer *renderer) {
    if (renderer->nextPacketIndex < renderer->packetCount) {
        return renderer->packets[renderer->nextPacketIndex].startSeconds;
    }
    return INFINITY;
}

static const PBSubtitleBitmapEntry *find_bitmap_entry(const PBSubtitleFrameRenderer *renderer, double seconds) {
    size_t low = 0;
    size_t high = renderer->bitmapEntryCount;
    const PBSubtitleBitmapEntry *found = NULL;
    while (low < high) {
        size_t middle = low + (high - low) / 2;
        if (renderer->bitmapEntries[middle].startSeconds <= seconds + 0.001) {
            found = &renderer->bitmapEntries[middle];
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    return found;
}

static bool append_cleared_display_set(PBSubtitleFrameRenderer *renderer, double startSeconds, double endSeconds) {
    return append_bitmap_entry(
        renderer,
        NULL,
        (PBSubtitleFrameInfo) { .kind = PBSubtitleFrameKindBitmap },
        startSeconds,
        endSeconds
    );
}

static bool make_bitmap_frame(
    PBSubtitleFrameRenderer *renderer,
    const AVSubtitle *subtitle,
    double startSeconds,
    double endSeconds
) {
    int minX = INT_MAX;
    int minY = INT_MAX;
    int maxX = 0;
    int maxY = 0;
    for (unsigned int index = 0; index < subtitle->num_rects; index++) {
        const AVSubtitleRect *rect = subtitle->rects[index];
        if (!rect || rect->type != SUBTITLE_BITMAP || rect->w <= 0 || rect->h <= 0) {
            continue;
        }
        if (!rect->data[0] || !rect->data[1] || rect->nb_colors <= 0) continue;
        minX = rect->x < minX ? rect->x : minX;
        minY = rect->y < minY ? rect->y : minY;
        maxX = rect->x + rect->w > maxX ? rect->x + rect->w : maxX;
        maxY = rect->y + rect->h > maxY ? rect->y + rect->h : maxY;
    }
    if (minX == INT_MAX || maxX <= minX || maxY <= minY) {
        return append_cleared_display_set(renderer, startSeconds, endSeconds);
    }

    int width = maxX - minX;
    int height = maxY - minY;
    size_t byteCount = (size_t)width * (size_t)height * 4;
    uint8_t *pixels = calloc(1, byteCount);
    if (!pixels) return false;

    for (unsigned int index = 0; index < subtitle->num_rects; index++) {
        const AVSubtitleRect *rect = subtitle->rects[index];
        if (!rect || rect->type != SUBTITLE_BITMAP || rect->w <= 0 || rect->h <= 0 ||
            !rect->data[0] || !rect->data[1] || rect->nb_colors <= 0) {
            continue;
        }
        const uint32_t *palette = (const uint32_t *)rect->data[1];
        unsigned int colorCount = rect->nb_colors > 256 ? 256 : (unsigned int)rect->nb_colors;
        uint8_t premulPalette[256][4];
        for (unsigned int c = 0; c < colorCount; c++) {
            uint32_t color = palette[c];
            unsigned int alpha = (color >> 24) & 0xff;
            premulPalette[c][0] = (uint8_t)((color & 0xff) * alpha / 255);
            premulPalette[c][1] = (uint8_t)(((color >> 8) & 0xff) * alpha / 255);
            premulPalette[c][2] = (uint8_t)(((color >> 16) & 0xff) * alpha / 255);
            premulPalette[c][3] = (uint8_t)alpha;
        }
        int baseY = rect->y - minY;
        int baseX = rect->x - minX;
        for (int y = 0; y < rect->h; y++) {
            const uint8_t *indices = rect->data[0] + y * rect->linesize[0];
            uint8_t *rowDestination = pixels + ((size_t)(baseY + y) * (size_t)width + (size_t)baseX) * 4;
            for (int x = 0; x < rect->w; x++) {
                unsigned int paletteIndex = indices[x];
                if (paletteIndex >= colorCount) continue;
                const uint8_t *source = premulPalette[paletteIndex];
                unsigned int alpha = source[3];
                if (alpha == 0) continue;
                uint8_t *dst = rowDestination + (size_t)x * 4;
                if (alpha == 255) {
                    dst[0] = source[0];
                    dst[1] = source[1];
                    dst[2] = source[2];
                    dst[3] = 255;
                } else {
                    blend_premultiplied_bgra(dst, source);
                }
            }
        }
    }

    PBSubtitleFrameInfo info = {
        .kind = PBSubtitleFrameKindBitmap,
        .canvasWidth = renderer->sourceWidth > 0 ? renderer->sourceWidth : maxX,
        .canvasHeight = renderer->sourceHeight > 0 ? renderer->sourceHeight : maxY,
        .contentX = minX,
        .contentY = minY,
        .contentWidth = width,
        .contentHeight = height,
        .bytesPerRow = width * 4,
    };
    return append_bitmap_entry(renderer, pixels, info, startSeconds, endSeconds);
}

static double subtitle_end_seconds(
    const PBSubtitleFrameRenderer *renderer,
    double startSeconds,
    unsigned int endDisplayTime
) {
    double declared = endDisplayTime == UINT32_MAX
        ? INFINITY
        : startSeconds + endDisplayTime / 1000.0;
    if (declared > startSeconds && declared < startSeconds + 3600.0) return declared;
    if (renderer->nextPacketIndex < renderer->packetCount) {
        double nextStart = renderer->packets[renderer->nextPacketIndex].startSeconds;
        if (nextStart > startSeconds) return nextStart;
    }
    return startSeconds + 5.0;
}

static bool append_packet(PBSubtitleFrameRenderer *renderer, const AVPacket *packet, double startSeconds) {
    if (renderer->packetCount >= renderer->packetCapacity) {
        size_t nextCapacity = renderer->packetCapacity > 0
            ? renderer->packetCapacity * 2
            : 64;
        PBSubtitlePacket *packets = realloc(renderer->packets, nextCapacity * sizeof(PBSubtitlePacket));
        if (!packets) return false;
        renderer->packets = packets;
        renderer->packetCapacity = nextCapacity;
    }
    AVPacket *copy = av_packet_clone(packet);
    if (!copy) return false;
    size_t index = renderer->packetCount;
    while (index > 0 && renderer->packets[index - 1].startSeconds > startSeconds) {
        renderer->packets[index] = renderer->packets[index - 1];
        index--;
    }
    renderer->packets[index] = (PBSubtitlePacket) {
        .packet = copy,
        .startSeconds = startSeconds,
    };
    renderer->packetCount++;
    if (index < renderer->nextPacketIndex) {
        avcodec_flush_buffers(renderer->decoder);
        renderer->nextPacketIndex = index;
        invalidate_bitmap_cache_from(renderer, startSeconds);
    }
    return true;
}

static uint64_t subtitle_packet_checksum(const AVPacket *packet) {
    uint64_t hash = 1469598103934665603ULL;
    for (int index = 0; index < packet->size; index++) {
        hash ^= packet->data[index];
        hash *= 1099511628211ULL;
    }
    return hash;
}

static uint64_t packet_identity_hash(int64_t timestamp, int size, uint64_t checksum) {
    uint64_t h = checksum ^ ((uint64_t)timestamp * 0x9e3779b97f4a7c15ULL) ^ ((uint64_t)(uint32_t)size * 0xbf58476d1ce4e5b9ULL);
    h ^= h >> 30;
    h *= 0xbf58476d1ce4e5b9ULL;
    h ^= h >> 27;
    h *= 0x94d049bb133111ebULL;
    h ^= h >> 31;
    return h;
}

static bool packet_was_ingested(
    const PBSubtitleFrameRenderer *renderer,
    int64_t timestamp,
    int size,
    uint64_t checksum
) {
    if (renderer->ingestedPacketCapacity == 0) return false;
    size_t mask = renderer->ingestedPacketCapacity - 1;
    size_t slot = (size_t)packet_identity_hash(timestamp, size, checksum) & mask;
    while (renderer->ingestedPackets[slot].occupied) {
        const PBSubtitlePacketIdentity *identity = &renderer->ingestedPackets[slot];
        if (identity->timestamp == timestamp && identity->size == size &&
            identity->checksum == checksum) {
            return true;
        }
        slot = (slot + 1) & mask;
    }
    return false;
}

static bool rehash_ingested_packets(PBSubtitleFrameRenderer *renderer, size_t newCapacity) {
    PBSubtitlePacketIdentity *table = calloc(newCapacity, sizeof(*table));
    if (!table) return false;
    size_t mask = newCapacity - 1;
    for (size_t index = 0; index < renderer->ingestedPacketCapacity; index++) {
        const PBSubtitlePacketIdentity *entry = &renderer->ingestedPackets[index];
        if (!entry->occupied) continue;
        size_t slot = (size_t)packet_identity_hash(entry->timestamp, entry->size, entry->checksum) & mask;
        while (table[slot].occupied) {
            slot = (slot + 1) & mask;
        }
        table[slot] = *entry;
    }
    free(renderer->ingestedPackets);
    renderer->ingestedPackets = table;
    renderer->ingestedPacketCapacity = newCapacity;
    return true;
}

static bool remember_ingested_packet(
    PBSubtitleFrameRenderer *renderer,
    int64_t timestamp,
    int size,
    uint64_t checksum
) {
    if (renderer->ingestedPacketCapacity == 0 ||
        (renderer->ingestedPacketCount + 1) * 10 >= renderer->ingestedPacketCapacity * 7) {
        size_t nextCapacity = renderer->ingestedPacketCapacity > 0
            ? renderer->ingestedPacketCapacity * 2
            : 128;
        if (!rehash_ingested_packets(renderer, nextCapacity)) return false;
    }
    size_t mask = renderer->ingestedPacketCapacity - 1;
    size_t slot = (size_t)packet_identity_hash(timestamp, size, checksum) & mask;
    while (renderer->ingestedPackets[slot].occupied) {
        slot = (slot + 1) & mask;
    }
    renderer->ingestedPackets[slot] = (PBSubtitlePacketIdentity) {
        .timestamp = timestamp,
        .size = size,
        .checksum = checksum,
        .occupied = 1,
    };
    renderer->ingestedPacketCount++;
    return true;
}

static bool append_text_cue(
    PBSubtitleFrameRenderer *renderer,
    const AVSubtitle *subtitle,
    double startSeconds,
    double endSeconds
) {
    CFStringRef text = PBFFmpegCopySubtitlePlainText(subtitle);
    if (!text) return false;
    if (renderer->textCueCount >= renderer->textCueCapacity) {
        size_t nextCapacity = renderer->textCueCapacity > 0
            ? renderer->textCueCapacity * 2
            : 64;
        PBSubtitleTextCue *cues = realloc(renderer->textCues, nextCapacity * sizeof(*cues));
        if (!cues) {
            CFRelease(text);
            return false;
        }
        renderer->textCues = cues;
        renderer->textCueCapacity = nextCapacity;
    }
    renderer->textCues[renderer->textCueCount++] = (PBSubtitleTextCue) {
        .startSeconds = startSeconds,
        .durationSeconds = endSeconds - startSeconds,
        .text = text,
    };
    return true;
}

static bool process_text_packet(PBSubtitleFrameRenderer *renderer, AVPacket *packet, double packetStartSeconds) {
    AVSubtitle subtitle = {0};
    int produced = 0;
    int result = avcodec_decode_subtitle2(renderer->decoder, &subtitle, &produced, packet);
    if (result < 0) return false;
    if (!produced) return true;
    double startSeconds = packetStartSeconds + subtitle.start_display_time / 1000.0;
    double endSeconds = subtitle_end_seconds(renderer, startSeconds, subtitle.end_display_time);
    long long startMilliseconds = llround(startSeconds * 1000.0);
    long long durationMilliseconds = llround((endSeconds - startSeconds) * 1000.0);
    for (unsigned int index = 0; index < subtitle.num_rects; index++) {
        AVSubtitleRect *rect = subtitle.rects[index];
        if (!rect || !rect->ass) continue;
        ass_process_chunk(
            renderer->assTrack,
            rect->ass,
            (int)strlen(rect->ass),
            startMilliseconds,
            durationMilliseconds
        );
    }
    renderer->assFrameCached = false;
    bool storedCue = append_text_cue(renderer, &subtitle, startSeconds, endSeconds);
    avsubtitle_free(&subtitle);
    return storedCue;
}

static bool append_pgs_display_set(PBSubtitleFrameRenderer *renderer, size_t length) {
    AVPacket *assembled = av_packet_alloc();
    if (!assembled) return false;
    if (av_new_packet(assembled, (int)length) < 0) {
        av_packet_free(&assembled);
        return false;
    }
    memcpy(assembled->data, renderer->displaySet, length);
    assembled->pts = renderer->displaySetPTS;
    assembled->dts = renderer->displaySetPTS;
    assembled->stream_index = renderer->streamIndex;
    bool appended = append_packet(renderer, assembled, renderer->displaySetStartSeconds);
    av_packet_free(&assembled);
    return appended;
}

static bool append_pgs_segments(PBSubtitleFrameRenderer *renderer, const AVPacket *packet, double startSeconds) {
    if (renderer->displaySetSize == 0) {
        renderer->displaySetStartSeconds = startSeconds;
        renderer->displaySetPTS = packet->pts != AV_NOPTS_VALUE
            ? packet->pts
            : packet->dts;
    }
    size_t required = renderer->displaySetSize + (size_t)packet->size;
    if (required > renderer->displaySetCapacity) {
        size_t grown = FFMAX(required, renderer->displaySetCapacity * 2);
        uint8_t *buffer = realloc(renderer->displaySet, grown);
        if (!buffer) return false;
        renderer->displaySet = buffer;
        renderer->displaySetCapacity = grown;
    }
    memcpy(renderer->displaySet + renderer->displaySetSize, packet->data, (size_t)packet->size);
    renderer->displaySetSize = required;

    while (renderer->displaySetScanOffset + 3 <= renderer->displaySetSize) {
        size_t offset = renderer->displaySetScanOffset;
        uint8_t type = renderer->displaySet[offset];
        size_t payload = ((size_t)renderer->displaySet[offset + 1] << 8) |
            renderer->displaySet[offset + 2];
        size_t segment = 3 + payload;
        if (offset + segment > renderer->displaySetSize) break;
        renderer->displaySetScanOffset = offset + segment;
        if (type != 0x80) continue;
        size_t length = renderer->displaySetScanOffset;
        bool appended = append_pgs_display_set(renderer, length);
        size_t remaining = renderer->displaySetSize - length;
        if (remaining > 0) {
            memmove(renderer->displaySet, renderer->displaySet + length, remaining);
        }
        renderer->displaySetSize = remaining;
        renderer->displaySetScanOffset = 0;
        renderer->displaySetPTS = AV_NOPTS_VALUE;
        if (!appended) return false;
        if (remaining == 0) break;
        renderer->displaySetStartSeconds = startSeconds;
    }
    return true;
}

static bool ingest_packet(PBSubtitleFrameRenderer *renderer, AVPacket *packet) {
    if (packet->stream_index != renderer->streamIndex ||
        packet->size <= 0 || !packet->data) return true;
    int64_t timestamp = packet->pts != AV_NOPTS_VALUE ? packet->pts : packet->dts;
    const uint64_t checksum = subtitle_packet_checksum(packet);
    if (packet_was_ingested(renderer, timestamp, packet->size, checksum)) return true;
    double startSeconds = timestamp != AV_NOPTS_VALUE
        ? (timestamp - renderer->streamStartTimestamp) * av_q2d(renderer->streamTimeBase)
        : 0;
    bool succeeded;
    if (is_text_codec(renderer->codecID)) {
        succeeded = process_text_packet(renderer, packet, startSeconds);
    } else if (renderer->codecID == AV_CODEC_ID_HDMV_PGS_SUBTITLE) {
        succeeded = append_pgs_segments(renderer, packet, startSeconds);
    } else {
        succeeded = append_packet(renderer, packet, startSeconds);
    }
    if (!succeeded) return false;
    renderer->lastConsumedStartSeconds = startSeconds;
    return remember_ingested_packet(renderer, timestamp, packet->size, checksum);
}

static int ingest_available_packets(PBSubtitleFrameRenderer *renderer, char *errorBuffer, size_t errorBufferSize) {
    if (!renderer->demuxSource || !renderer->ingestPacket) return 0;
    renderer->ingestPollCount++;
    int ingested = 0;
    while (true) {
        int result = PBFFmpegDemuxSourceCopyNextPacketIfAvailable(
            renderer->demuxSource,
            renderer->streamIndex,
            renderer->ingestPacket
        );
        if (result == AVERROR(EAGAIN) || result == AVERROR_EOF) break;
        if (result < 0) {
            set_av_error(errorBuffer, errorBufferSize, "Read shared subtitle packet", result);
            return -1;
        }
        bool succeeded = ingest_packet(renderer, renderer->ingestPacket);
        av_packet_unref(renderer->ingestPacket);
        if (!succeeded) {
            set_error(errorBuffer, errorBufferSize, "Decode subtitle frame packet");
            return -1;
        }
        ingested++;
    }
    renderer->droppedPacketCount = PBFFmpegDemuxSourceGetDroppedPacketCount(
        renderer->demuxSource,
        renderer->streamIndex
    );
    int hasPackets = 0;
    int subscribers = 0;
    long long bufferedBytes = 0;
    unsigned long long droppedPackets = 0;
    PBFFmpegDemuxSourceGetQueueState(
        renderer->demuxSource,
        renderer->streamIndex,
        &hasPackets,
        &subscribers,
        &bufferedBytes,
        &droppedPackets
    );
    renderer->lastQueueSubscribers = subscribers;
    renderer->lastQueueHasPackets = hasPackets;
    return ingested;
}

static PBSubtitleFrameRenderer *create_subtitle_frame_renderer(
    AVFormatContext *format,
    PBFFmpegDemuxSource *demuxSource,
    int streamIndex,
    char *errorBuffer,
    size_t errorBufferSize
) {
    if (!format || streamIndex < 0) {
        set_error(errorBuffer, errorBufferSize, "Invalid subtitle frame renderer call");
        return NULL;
    }
    int result = 0;
    if (streamIndex >= (int)format->nb_streams) {
        set_error(errorBuffer, errorBufferSize, "Subtitle frame stream index is unavailable");
        return NULL;
    }
    AVStream *stream = format->streams[streamIndex];
    enum AVCodecID codecID = stream->codecpar->codec_id;
    if (!is_text_codec(codecID) && !is_bitmap_codec(codecID)) {
        set_error(errorBuffer, errorBufferSize, "Subtitle frame codec is unsupported");
        return NULL;
    }
    const AVCodec *codec = avcodec_find_decoder(codecID);
    if (!codec) {
        set_error(errorBuffer, errorBufferSize, "Subtitle frame decoder is unavailable");
        return NULL;
    }

    PBSubtitleFrameRenderer *renderer = calloc(1, sizeof(PBSubtitleFrameRenderer));
    if (!renderer) {
        set_error(errorBuffer, errorBufferSize, "Unable to allocate subtitle frame renderer");
        return NULL;
    }
    renderer->codecID = codecID;
    renderer->streamIndex = streamIndex;
    renderer->streamTimeBase = stream->time_base;
    renderer->coveredStartSeconds = INFINITY;
    renderer->decoder = avcodec_alloc_context3(codec);
    if (!renderer->decoder) {
        set_error(errorBuffer, errorBufferSize, "Unable to allocate subtitle decoder");
        PBSubtitleFrameRendererDestroy(renderer);
        return NULL;
    }
    result = avcodec_parameters_to_context(renderer->decoder, stream->codecpar);
    if (result >= 0) {
        renderer->decoder->pkt_timebase = stream->time_base;
        result = avcodec_open2(renderer->decoder, codec, NULL);
    }
    if (result < 0) {
        set_av_error(errorBuffer, errorBufferSize, "Open subtitle frame decoder", result);
        PBSubtitleFrameRendererDestroy(renderer);
        return NULL;
    }

    renderer->parser = format->iformat && format->iformat->name &&
        (strstr(format->iformat->name, "mpegts") != NULL ||
         strstr(format->iformat->name, "mpegps") != NULL)
        ? av_parser_init(codecID)
        : NULL;
    renderer->sourceWidth = renderer->decoder->width;
    renderer->sourceHeight = renderer->decoder->height;
    if (renderer->sourceWidth <= 0 || renderer->sourceHeight <= 0) {
        for (unsigned int index = 0; index < format->nb_streams; index++) {
            AVCodecParameters *parameters = format->streams[index]->codecpar;
            if (parameters->codec_type == AVMEDIA_TYPE_VIDEO &&
                parameters->width > 0 && parameters->height > 0) {
                renderer->sourceWidth = parameters->width;
                renderer->sourceHeight = parameters->height;
                break;
            }
        }
    }

    if (is_text_codec(codecID)) {
        renderer->assLibrary = ass_library_init();
        renderer->assRenderer = renderer->assLibrary
            ? ass_renderer_init(renderer->assLibrary)
            : NULL;
        renderer->assTrack = renderer->assLibrary
            ? ass_new_track(renderer->assLibrary)
            : NULL;
        if (!renderer->assLibrary || !renderer->assRenderer || !renderer->assTrack) {
            set_error(errorBuffer, errorBufferSize, "Initialize libass subtitle renderer");
            PBSubtitleFrameRendererDestroy(renderer);
            return NULL;
        }
        ass_set_fonts(renderer->assRenderer, NULL, "Helvetica Neue", ASS_FONTPROVIDER_AUTODETECT, NULL, 1);
        if (stream->codecpar->extradata && stream->codecpar->extradata_size > 0) {
            ass_process_codec_private(
                renderer->assTrack,
                (char *)stream->codecpar->extradata,
                stream->codecpar->extradata_size
            );
        } else {
            ass_process_data(renderer->assTrack, (char *)default_ass_header, (int)strlen(default_ass_header));
        }
    }

    renderer->streamStartTimestamp = stream_start_timestamp(format, stream);
    AVPacket *packet = av_packet_alloc();
    if (!packet) {
        set_error(errorBuffer, errorBufferSize, "Unable to allocate subtitle frame packet");
        PBSubtitleFrameRendererDestroy(renderer);
        return NULL;
    }
    if (demuxSource) {
        renderer->demuxSource = demuxSource;
        renderer->ingestPacket = packet;
        if (ingest_available_packets(renderer, errorBuffer, errorBufferSize) < 0) {
            PBSubtitleFrameRendererDestroy(renderer);
            return NULL;
        }
        return renderer;
    }
    while ((result = av_read_frame(format, packet)) >= 0) {
        bool succeeded = ingest_packet(renderer, packet);
        av_packet_unref(packet);
        if (!succeeded) {
            av_packet_free(&packet);
            set_error(errorBuffer, errorBufferSize, "Decode subtitle frame packet");
            PBSubtitleFrameRendererDestroy(renderer);
            return NULL;
        }
    }
    av_packet_free(&packet);
    if (result != AVERROR_EOF) {
        set_av_error(errorBuffer, errorBufferSize, "Read subtitle frame packet", result);
        PBSubtitleFrameRendererDestroy(renderer);
        return NULL;
    }
    if (is_text_codec(codecID)) avcodec_flush_buffers(renderer->decoder);
    return renderer;
}

PBSubtitleFrameRenderer *PBSubtitleFrameRendererCreate(
    const char *path,
    int streamIndex,
    PBFFmpegSourceReadMonitor *monitor,
    PBFFmpegReadCancellation *cancellation,
    char *errorBuffer,
    size_t errorBufferSize
) {
    if (!path || streamIndex < 0) {
        set_error(errorBuffer, errorBufferSize, "Invalid subtitle frame renderer call");
        return NULL;
    }
    PBFFmpegMonitoredSource *source = PBFFmpegMonitoredSourceOpen(
        path,
        monitor,
        cancellation,
        errorBuffer,
        errorBufferSize
    );
    if (!source) return NULL;
    PBSubtitleFrameRenderer *renderer = create_subtitle_frame_renderer(
        PBFFmpegMonitoredSourceGetFormatContext(source),
        NULL,
        streamIndex,
        errorBuffer,
        errorBufferSize
    );
    PBFFmpegMonitoredSourceClose(&source);
    return renderer;
}

PBSubtitleFrameRenderer *PBSubtitleFrameRendererCreateWithDemuxSource(
    PBFFmpegDemuxSource *source,
    int streamIndex,
    double startSeconds,
    char *errorBuffer,
    size_t errorBufferSize
) {
    AVFormatContext *format = PBFFmpegDemuxSourceGetFormatContext(source);
    if (!format || streamIndex < 0) {
        set_error(errorBuffer, errorBufferSize, "Invalid shared subtitle frame renderer call");
        return NULL;
    }
    double takeoverSeconds = isfinite(startSeconds) && startSeconds > 0
        ? startSeconds
        : 0;
    uint64_t token = PBFFmpegDemuxSourceTakeOverStream(
        source,
        streamIndex,
        (int64_t)llround(takeoverSeconds * AV_TIME_BASE)
    );
    if (token == 0) {
        set_error(errorBuffer, errorBufferSize, "The shared subtitle stream has no queue");
        return NULL;
    }
    PBFFmpegDemuxSourceReplayHistoryFrom(
        source,
        streamIndex,
        isfinite(startSeconds) && startSeconds > 0 ? startSeconds : 0
    );
    PBSubtitleFrameRenderer *renderer = create_subtitle_frame_renderer(
        format,
        source,
        streamIndex,
        errorBuffer,
        errorBufferSize
    );
    if (!renderer) {
        PBFFmpegDemuxSourceReleaseStream(source, streamIndex, token);
        return NULL;
    }
    renderer->subscriptionToken = token;
    return renderer;
}

int PBSubtitleFrameRendererIngestAvailablePackets(
    PBSubtitleFrameRenderer *renderer,
    char *errorBuffer,
    size_t errorBufferSize
) {
    if (!renderer) {
        set_error(errorBuffer, errorBufferSize, "Invalid subtitle ingest call");
        return -1;
    }
    return ingest_available_packets(renderer, errorBuffer, errorBufferSize);
}

void PBSubtitleFrameRendererDestroy(PBSubtitleFrameRenderer *renderer) {
    if (!renderer) return;
    if (renderer->demuxSource) {
        PBFFmpegDemuxSourceReleaseStream(renderer->demuxSource, renderer->streamIndex, renderer->subscriptionToken);
    }
    av_parser_close(renderer->parser);
    renderer->parser = NULL;
    free(renderer->displaySet);
    av_packet_free(&renderer->ingestPacket);
    free(renderer->ingestedPackets);
    clear_bitmap_cache(renderer);
    for (size_t index = 0; index < renderer->packetCount; index++) {
        av_packet_free(&renderer->packets[index].packet);
    }
    free(renderer->packets);
    for (size_t index = 0; index < renderer->textCueCount; index++) {
        CFRelease(renderer->textCues[index].text);
    }
    free(renderer->textCues);
    avcodec_free_context(&renderer->decoder);
    if (renderer->assTrack) ass_free_track(renderer->assTrack);
    if (renderer->assRenderer) ass_renderer_done(renderer->assRenderer);
    if (renderer->assLibrary) ass_library_done(renderer->assLibrary);
    free(renderer);
}

uint64_t PBSubtitleFrameRendererGetDecodedPacketCount(const PBSubtitleFrameRenderer *renderer) {
    return renderer ? renderer->decodedPacketCount : 0;
}

PBSubtitleFrameRendererState PBSubtitleFrameRendererCopyState(const PBSubtitleFrameRenderer *renderer) {
    PBSubtitleFrameRendererState state = {0};
    if (!renderer) return state;
    state.queueHasPackets = renderer->lastQueueHasPackets;
    state.queueSubscribers = renderer->lastQueueSubscribers;
    state.ingestedPacketCount = renderer->ingestedPacketCount;
    state.ingestPollCount = renderer->ingestPollCount;
    state.droppedPacketCount = renderer->droppedPacketCount;
    state.heldPacketCount = renderer->packetCount;
    state.decodedPacketCount = renderer->decodedPacketCount;
    state.displaySetCount = renderer->bitmapEntryCount;
    state.decodeCursor = renderer->nextPacketIndex;
    state.firstPacketSeconds = renderer->packetCount > 0
        ? renderer->packets[0].startSeconds
        : NAN;
    state.lastPacketSeconds = renderer->packetCount > 0
        ? renderer->packets[renderer->packetCount - 1].startSeconds
        : NAN;
    state.lastConsumedStartSeconds = renderer->lastConsumedStartSeconds;
    state.coveredStartSeconds = renderer->coveredStartSeconds;
    state.coveredEndSeconds = renderer->bitmapEntryCount > 0
        ? renderer->bitmapEntries[renderer->bitmapEntryCount - 1].endSeconds
        : NAN;
    state.lastPacketSize = renderer->lastPacketSize;
    state.lastPacketHasPresentationTime = renderer->lastPacketHasPresentationTime;
    state.lastPacketSegmentType = renderer->lastPacketSegmentType;
    state.lastPacketSegmentLength = renderer->lastPacketSegmentLength;
    state.lastDecodeResult = renderer->lastDecodeResult;
    state.lastDecodeProduced = renderer->lastDecodeProduced;
    state.lastSubtitleRectCount = renderer->lastSubtitleRectCount;
    state.lastSubtitleFormat = renderer->lastSubtitleFormat;
    state.lastSubtitleStartDisplayTime = renderer->lastSubtitleStartDisplayTime;
    state.lastSubtitleEndDisplayTime = renderer->lastSubtitleEndDisplayTime;
    return state;
}

int PBSubtitleFrameRendererGetTextCueCount(const PBSubtitleFrameRenderer *renderer) {
    return renderer && renderer->textCueCount <= INT_MAX
        ? (int)renderer->textCueCount
        : 0;
}

bool PBSubtitleFrameRendererCopyTextCue(
    const PBSubtitleFrameRenderer *renderer,
    int index,
    double *startSecondsOut,
    double *durationSecondsOut,
    CFStringRef *textOut
) {
    if (!renderer || index < 0 ||
        (size_t)index >= renderer->textCueCount ||
        !startSecondsOut || !durationSecondsOut || !textOut) return false;
    const PBSubtitleTextCue *cue = &renderer->textCues[index];
    *startSecondsOut = cue->startSeconds;
    *durationSecondsOut = cue->durationSeconds;
    *textOut = CFRetain(cue->text);
    return true;
}

static PBSubtitleFrameResult copy_pixels_with_hash(
    PBSubtitleFrameRenderer *renderer,
    const uint8_t *pixels,
    PBSubtitleFrameInfo info,
    uint64_t hash,
    uint64_t knownChangeIdentifier,
    CFDataRef *dataOut,
    PBSubtitleFrameInfo *infoOut
) {
    if (renderer->hadFrame && renderer->lastHash == hash &&
        knownChangeIdentifier != 0 && knownChangeIdentifier == renderer->changeIdentifier) {
        info.changeIdentifier = renderer->changeIdentifier;
        *infoOut = info;
        return PBSubtitleFrameResultUnchanged;
    }
    if (!renderer->hadFrame || renderer->lastHash != hash) {
        renderer->changeIdentifier++;
        renderer->lastHash = hash;
    }
    renderer->hadFrame = true;
    info.changeIdentifier = renderer->changeIdentifier;
    size_t byteCount = (size_t)info.bytesPerRow * (size_t)info.contentHeight;
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, pixels, (CFIndex)byteCount);
    if (!data) return PBSubtitleFrameResultError;
    *dataOut = data;
    *infoOut = info;
    return PBSubtitleFrameResultFrame;
}

static PBSubtitleFrameResult copy_pixels(
    PBSubtitleFrameRenderer *renderer,
    const uint8_t *pixels,
    PBSubtitleFrameInfo info,
    uint64_t knownChangeIdentifier,
    CFDataRef *dataOut,
    PBSubtitleFrameInfo *infoOut
) {
    uint64_t hash = compute_frame_hash(&info, pixels);
    return copy_pixels_with_hash(renderer, pixels, info, hash, knownChangeIdentifier, dataOut, infoOut);
}

static PBSubtitleFrameResult copy_empty_frame(PBSubtitleFrameRenderer *renderer, PBSubtitleFrameInfo *infoOut) {
    if (renderer->hadFrame) renderer->changeIdentifier++;
    renderer->hadFrame = false;
    memset(infoOut, 0, sizeof(*infoOut));
    infoOut->kind = is_bitmap_codec(renderer->codecID)
        ? PBSubtitleFrameKindBitmap
        : PBSubtitleFrameKindLibass;
    infoOut->changeIdentifier = renderer->changeIdentifier;
    return PBSubtitleFrameResultEmpty;
}

static void text_frame_interval(
    const PBSubtitleFrameRenderer *renderer,
    double timeSeconds,
    double *startSecondsOut,
    double *endSecondsOut
) {
    double start = 0.0;
    double end = 0.0;
    bool found = false;
    for (size_t index = 0; index < renderer->textCueCount; index++) {
        const PBSubtitleTextCue *cue = &renderer->textCues[index];
        if (timeSeconds < cue->startSeconds) continue;
        if (timeSeconds >= cue->startSeconds + cue->durationSeconds) continue;
        double cueEnd = cue->startSeconds + cue->durationSeconds;
        if (!found || cue->startSeconds < start) start = cue->startSeconds;
        if (!found || cueEnd > end) end = cueEnd;
        found = true;
    }
    *startSecondsOut = found ? start : 0.0;
    *endSecondsOut = found ? end : 0.0;
}

static PBSubtitleFrameResult copy_ass_frame(
    PBSubtitleFrameRenderer *renderer,
    double timeSeconds,
    int viewportWidth,
    int viewportHeight,
    uint64_t knownChangeIdentifier,
    CFDataRef *dataOut,
    PBSubtitleFrameInfo *infoOut
) {
    int width = viewportWidth > 0 ? viewportWidth : 1920;
    int height = viewportHeight > 0 ? viewportHeight : 1080;
    if (width != renderer->lastAssViewportWidth || height != renderer->lastAssViewportHeight) {
        ass_set_frame_size(renderer->assRenderer, width, height);
        ass_set_storage_size(renderer->assRenderer, width, height);
        renderer->lastAssViewportWidth = width;
        renderer->lastAssViewportHeight = height;
        renderer->assFrameCached = false;
    }
    int changed = 0;
    ASS_Image *images = ass_render_frame(
        renderer->assRenderer,
        renderer->assTrack,
        llround(timeSeconds * 1000.0),
        &changed
    );
    if (images == NULL) {
        renderer->assFrameCached = true;
        return copy_empty_frame(renderer, infoOut);
    }
    if (changed == 0 && renderer->assFrameCached) {
        if (!renderer->hadFrame) {
            return copy_empty_frame(renderer, infoOut);
        }
        if (knownChangeIdentifier != 0 && knownChangeIdentifier == renderer->changeIdentifier) {
            *infoOut = renderer->lastAssInfo;
            return PBSubtitleFrameResultUnchanged;
        }
    }
    int minX = width;
    int minY = height;
    int maxX = 0;
    int maxY = 0;
    for (ASS_Image *image = images; image; image = image->next) {
        int x0 = image->dst_x < 0 ? 0 : image->dst_x;
        int y0 = image->dst_y < 0 ? 0 : image->dst_y;
        int x1 = image->dst_x + image->w > width ? width : image->dst_x + image->w;
        int y1 = image->dst_y + image->h > height ? height : image->dst_y + image->h;
        if (x1 <= x0 || y1 <= y0) continue;
        minX = x0 < minX ? x0 : minX;
        minY = y0 < minY ? y0 : minY;
        maxX = x1 > maxX ? x1 : maxX;
        maxY = y1 > maxY ? y1 : maxY;
    }
    if (maxX <= minX || maxY <= minY) {
        renderer->assFrameCached = true;
        return copy_empty_frame(renderer, infoOut);
    }

    int contentWidth = maxX - minX;
    int contentHeight = maxY - minY;
    size_t byteCount = (size_t)contentWidth * (size_t)contentHeight * 4;
    uint8_t *pixels = calloc(1, byteCount);
    if (!pixels) return PBSubtitleFrameResultError;
    for (ASS_Image *image = images; image; image = image->next) {
        unsigned int red = (image->color >> 24) & 0xff;
        unsigned int green = (image->color >> 16) & 0xff;
        unsigned int blue = (image->color >> 8) & 0xff;
        unsigned int opacity = 255 - (image->color & 0xff);
        if (opacity == 0) continue;
        int startY = image->dst_y < minY ? minY - image->dst_y : 0;
        int endY = image->dst_y + image->h > maxY ? maxY - image->dst_y : image->h;
        int startX = image->dst_x < minX ? minX - image->dst_x : 0;
        int endX = image->dst_x + image->w > maxX ? maxX - image->dst_x : image->w;
        for (int y = startY; y < endY; y++) {
            int destinationY = image->dst_y + y;
            const uint8_t *coverage = image->bitmap + y * image->stride;
            uint8_t *rowDestination = pixels + (size_t)(destinationY - minY) * (size_t)contentWidth * 4;
            for (int x = startX; x < endX; x++) {
                unsigned int alpha = coverage[x] * opacity / 255;
                if (alpha == 0) continue;
                uint8_t source[4] = {
                    (uint8_t)(blue * alpha / 255),
                    (uint8_t)(green * alpha / 255),
                    (uint8_t)(red * alpha / 255),
                    (uint8_t)alpha,
                };
                uint8_t *dst = rowDestination + (size_t)(image->dst_x + x - minX) * 4;
                if (alpha == 255) {
                    dst[0] = source[0];
                    dst[1] = source[1];
                    dst[2] = source[2];
                    dst[3] = 255;
                } else {
                    blend_premultiplied_bgra(dst, source);
                }
            }
        }
    }
    double cueStart = 0.0;
    double cueEnd = 0.0;
    text_frame_interval(renderer, timeSeconds, &cueStart, &cueEnd);
    PBSubtitleFrameInfo info = {
        .kind = PBSubtitleFrameKindLibass,
        .canvasWidth = width,
        .canvasHeight = height,
        .contentX = minX,
        .contentY = minY,
        .contentWidth = contentWidth,
        .contentHeight = contentHeight,
        .bytesPerRow = contentWidth * 4,
        .startSeconds = cueStart,
        .endSeconds = cueEnd,
    };
    PBSubtitleFrameResult result = copy_pixels(
        renderer,
        pixels,
        info,
        knownChangeIdentifier,
        dataOut,
        infoOut
    );
    free(pixels);
    if (result == PBSubtitleFrameResultFrame || result == PBSubtitleFrameResultUnchanged) {
        renderer->lastAssInfo = *infoOut;
        renderer->assFrameCached = true;
    }
    return result;
}

static PBSubtitleFrameResult copy_bitmap_frame(
    PBSubtitleFrameRenderer *renderer,
    double timeSeconds,
    uint64_t knownChangeIdentifier,
    CFDataRef *dataOut,
    PBSubtitleFrameInfo *infoOut,
    char *errorBuffer,
    size_t errorBufferSize
) {
    if (timeSeconds + 0.001 >= renderer->coveredStartSeconds &&
        timeSeconds + 0.001 < bitmap_cache_covered_end(renderer)) {
        const PBSubtitleBitmapEntry *entry = find_bitmap_entry(renderer, timeSeconds);
        if (!entry || !entry->pixels || timeSeconds >= entry->endSeconds - 0.001) {
            return copy_empty_frame(renderer, infoOut);
        }
        return copy_pixels_with_hash(
            renderer,
            entry->pixels,
            entry->info,
            entry->contentHash,
            knownChangeIdentifier,
            dataOut,
            infoOut
        );
    }

    size_t low = 0;
    size_t high = renderer->packetCount;
    while (low < high) {
        size_t middle = low + (high - low) / 2;
        if (renderer->packets[middle].startSeconds <= timeSeconds + 0.001) {
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    size_t packetsUpToTime = low;

    bool rewinds = renderer->bitmapEntryCount > 0 &&
        timeSeconds + 0.001 < renderer->coveredStartSeconds;
    bool skipsAhead = packetsUpToTime >
        renderer->nextPacketIndex + (size_t)PB_SUBTITLE_BITMAP_DECODE_BUDGET;
    if (rewinds || skipsAhead) {
        size_t restart = packetsUpToTime > 0 ? packetsUpToTime - 1 : 0;
        while (restart > 0 &&
               renderer->packets[restart - 1].startSeconds ==
                   renderer->packets[restart].startSeconds) {
            restart--;
        }
        renderer->nextPacketIndex = restart;
        avcodec_flush_buffers(renderer->decoder);
        clear_bitmap_cache(renderer);
    }

    int budget = PB_SUBTITLE_BITMAP_DECODE_BUDGET;
    while (renderer->nextPacketIndex < renderer->packetCount &&
           renderer->packets[renderer->nextPacketIndex].startSeconds <= timeSeconds + 0.001) {
        bool startsDisplaySet = renderer->nextPacketIndex == 0 ||
            renderer->packets[renderer->nextPacketIndex].startSeconds !=
                renderer->packets[renderer->nextPacketIndex - 1].startSeconds;
        if (budget <= 0 && startsDisplaySet) break;
        budget--;
        PBSubtitlePacket *item = &renderer->packets[renderer->nextPacketIndex++];
        renderer->lastConsumedStartSeconds = item->startSeconds;
        renderer->decodedPacketCount++;
        AVSubtitle subtitle = {0};
        int produced = 0;
        renderer->lastPacketSize = item->packet->size;
        renderer->lastPacketHasPresentationTime = item->packet->pts != AV_NOPTS_VALUE;
        renderer->lastPacketSegmentType = item->packet->size >= 1
            ? item->packet->data[0]
            : -1;
        renderer->lastPacketSegmentLength = item->packet->size >= 3
            ? (item->packet->data[1] << 8) | item->packet->data[2]
            : -1;
        int result = avcodec_decode_subtitle2(renderer->decoder, &subtitle, &produced, item->packet);
        renderer->lastDecodeResult = result;
        renderer->lastDecodeProduced = produced;
        renderer->lastSubtitleRectCount = produced ? subtitle.num_rects : 0;
        renderer->lastSubtitleFormat = produced ? subtitle.format : 0;
        renderer->lastSubtitleStartDisplayTime = produced ? subtitle.start_display_time : 0;
        renderer->lastSubtitleEndDisplayTime = produced ? subtitle.end_display_time : 0;
        if (result < 0) {
            set_av_error(errorBuffer, errorBufferSize, "Decode bitmap subtitle", result);
            return PBSubtitleFrameResultError;
        }
        if (!produced) continue;
        if (renderer->decoder->width > 0 && renderer->decoder->height > 0 &&
            (renderer->decoder->width != renderer->sourceWidth ||
             renderer->decoder->height != renderer->sourceHeight)) {
            renderer->sourceWidth = renderer->decoder->width;
            renderer->sourceHeight = renderer->decoder->height;
            clear_bitmap_cache(renderer);
        }
        double startSeconds = item->startSeconds + subtitle.start_display_time / 1000.0;
        double endSeconds = subtitle_end_seconds(renderer, startSeconds, subtitle.end_display_time);
        bool succeeded = make_bitmap_frame(renderer, &subtitle, startSeconds, endSeconds);
        avsubtitle_free(&subtitle);
        if (!succeeded) {
            set_error(errorBuffer, errorBufferSize, "Compose bitmap subtitle frame");
            return PBSubtitleFrameResultError;
        }
    }

    const PBSubtitleBitmapEntry *entry = find_bitmap_entry(renderer, timeSeconds);
    if (!entry || !entry->pixels || timeSeconds >= entry->endSeconds - 0.001) {
        return copy_empty_frame(renderer, infoOut);
    }
    return copy_pixels_with_hash(
        renderer,
        entry->pixels,
        entry->info,
        entry->contentHash,
        knownChangeIdentifier,
        dataOut,
        infoOut
    );
}

PBSubtitleFrameResult PBSubtitleFrameRendererCopyFrameIfChanged(
    PBSubtitleFrameRenderer *renderer,
    double timeSeconds,
    int viewportWidth,
    int viewportHeight,
    uint64_t knownChangeIdentifier,
    CFDataRef *bgraDataOut,
    PBSubtitleFrameInfo *infoOut,
    char *errorBuffer,
    size_t errorBufferSize
) {
    if (!renderer || !isfinite(timeSeconds) || !bgraDataOut || !infoOut) {
        set_error(errorBuffer, errorBufferSize, "Invalid subtitle frame copy call");
        return PBSubtitleFrameResultError;
    }
    *bgraDataOut = NULL;
    if (is_bitmap_codec(renderer->codecID)) {
        return copy_bitmap_frame(
            renderer,
            timeSeconds,
            knownChangeIdentifier,
            bgraDataOut,
            infoOut,
            errorBuffer,
            errorBufferSize
        );
    }
    return copy_ass_frame(
        renderer,
        timeSeconds,
        viewportWidth,
        viewportHeight,
        knownChangeIdentifier,
        bgraDataOut,
        infoOut
    );
}

PBSubtitleFrameResult PBSubtitleFrameRendererCopyFrame(
    PBSubtitleFrameRenderer *renderer,
    double timeSeconds,
    int viewportWidth,
    int viewportHeight,
    CFDataRef *bgraDataOut,
    PBSubtitleFrameInfo *infoOut,
    char *errorBuffer,
    size_t errorBufferSize
) {
    return PBSubtitleFrameRendererCopyFrameIfChanged(
        renderer,
        timeSeconds,
        viewportWidth,
        viewportHeight,
        0,
        bgraDataOut,
        infoOut,
        errorBuffer,
        errorBufferSize
    );
}
