#include "TVMedia.h"
#include <libavcodec/packet.h>
#include <libavformat/avformat.h>
#include <libavutil/mem.h>
#include <libavutil/time.h>
#include <stdatomic.h>
#include <errno.h>
#include <string.h>
#include <strings.h>

struct TVMBroadcast {
    atomic_bool cancelled;
    char *url, *headers;
    AVFormatContext *input, *output;
    AVIOContext *sink;
    AVPacket *packet;
    int *map;
    unsigned stream_count;
    int dash;
    uint8_t *bytes;
    size_t capacity, length, position;
    int terminal;
};

static int interrupted(void *context) {
    return atomic_load(&((TVMBroadcast *)context)->cancelled);
}

static int write_bytes(void *context, const uint8_t *data, int length) {
    TVMBroadcast *s = context;
    const size_t limit = 16 * 1024 * 1024;
    if (interrupted(s)) return AVERROR_EXIT;
    if (length < 0 || (size_t)length > limit - s->length) return AVERROR(ENOBUFS);
    size_t needed = s->length + (size_t)length;
    if (needed > s->capacity) {
        size_t capacity = FFMIN(limit, FFMAX(needed, 2 * s->capacity + 32768));
        uint8_t *next = av_realloc(s->bytes, capacity);
        if (!next) return AVERROR(ENOMEM);
        s->bytes = next;
        s->capacity = capacity;
    }
    memcpy(s->bytes + s->length, data, (size_t)length);
    s->length = needed;
    return length;
}

TVMBroadcast *tvm_broadcast_create(const char *url, const char *headers, int dash) {
    static const char *const prefixes[] = {"rtsp://", "rtsps://", "rtmp://", "rtmps://", "udp://", "rtp://"};
    int allowed = 0;
    for (unsigned i = 0; url && i < sizeof(prefixes) / sizeof(prefixes[0]); i++)
        if (!strncasecmp(url, prefixes[i], strlen(prefixes[i]))) allowed = 1;
    if (dash) {
        const char *loopback = "http://127.0.0.1:";
        if (!url || strncmp(url, loopback, strlen(loopback))) return NULL;
        const char *port = url + strlen(loopback);
        size_t digits = strspn(port, "0123456789");
        if (!digits || digits > 5 || strncmp(port + digits, "/dash-cache/", 12)) return NULL;
    } else if (!allowed) return NULL;
    TVMBroadcast *s = av_mallocz(sizeof(*s));
    if (!s) return NULL;
    atomic_init(&s->cancelled, 0);
    s->dash = dash;
    s->url = av_strdup(url);
    s->headers = av_strdup(headers ? headers : "");
    s->packet = av_packet_alloc();
    if (s->url && s->headers && s->packet) return s;
    tvm_broadcast_free(s);
    return NULL;
}

static int open_broadcast(TVMBroadcast *s) {
    s->input = avformat_alloc_context();
    if (!s->input) return AVERROR(ENOMEM);
    s->input->interrupt_callback = (AVIOInterruptCB){interrupted, s};
    AVDictionary *options = NULL;
    av_dict_set(&options, "protocol_whitelist", s->dash ? "http,tcp" : "tcp,tls,udp,rtp,rtmp,rtmps", 0);
    av_dict_set(&options, "rw_timeout", "20000000", 0);
    if (!strncasecmp(s->url, "rtsp", 4)) {
        av_dict_set(&options, "rtsp_transport", "tcp", 0);
        av_dict_set(&options, "timeout", "20000000", 0);
    }
    if (*s->headers) av_dict_set(&options, "headers", s->headers, 0);
    const AVInputFormat *format = s->dash ? av_find_input_format("dash") : NULL;
    int ret = s->dash && !format ? AVERROR_DEMUXER_NOT_FOUND : avformat_open_input(&s->input, s->url, format, &options);
    av_dict_free(&options);
    if (ret < 0) return ret;
    ret = avformat_find_stream_info(s->input, NULL);
    if (ret < 0) return ret;
    ret = avformat_alloc_output_context2(&s->output, NULL, "mpegts", NULL);
    if (ret < 0) return ret;
    s->stream_count = s->input->nb_streams;
    s->map = av_malloc_array(s->stream_count, sizeof(*s->map));
    if (!s->map) return AVERROR(ENOMEM);
    for (unsigned i = 0; i < s->stream_count; i++) {
        const AVStream *in = s->input->streams[i];
        s->map[i] = -1;
        if (in->codecpar->codec_type != AVMEDIA_TYPE_VIDEO && in->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) continue;
        AVStream *out = avformat_new_stream(s->output, NULL);
        if (!out) return AVERROR(ENOMEM);
        ret = avcodec_parameters_copy(out->codecpar, in->codecpar);
        if (ret < 0) return ret;
        out->codecpar->codec_tag = 0;
        out->time_base = in->time_base;
        av_dict_copy(&out->metadata, in->metadata, 0);
        out->disposition = in->disposition;
        s->map[i] = out->index;
    }
    if (!s->output->nb_streams) return AVERROR_STREAM_NOT_FOUND;
    uint8_t *buffer = av_malloc(32768);
    if (!buffer) return AVERROR(ENOMEM);
    s->sink = avio_alloc_context(buffer, 32768, 1, s, NULL, write_bytes, NULL);
    if (!s->sink) { av_free(buffer); return AVERROR(ENOMEM); }
    s->output->pb = s->sink;
    s->output->flags |= AVFMT_FLAG_CUSTOM_IO | AVFMT_FLAG_FLUSH_PACKETS;
    return avformat_write_header(s->output, NULL);
}

int tvm_broadcast_read(TVMBroadcast *s, uint8_t *dst, int size) {
    if (!s || !dst || size <= 0) return AVERROR(EINVAL);
    if (interrupted(s)) return AVERROR_EXIT;
    if (!s->input && !s->terminal) {
        int ret = open_broadcast(s);
        if (ret < 0) s->terminal = ret;
    }
    while (s->position == s->length) {
        if (s->terminal) return s->terminal == AVERROR_EOF ? 0 : s->terminal;
        if (interrupted(s)) return AVERROR_EXIT;
        s->position = s->length = 0;
        int ret = av_read_frame(s->input, s->packet);
        if (ret == AVERROR(EAGAIN)) { av_usleep(1000); continue; }
        if (ret < 0) {
            s->terminal = ret;
            if (ret == AVERROR_EOF) { av_write_trailer(s->output); avio_flush(s->sink); }
            continue;
        }
        unsigned i = (unsigned)s->packet->stream_index;
        if (i < s->stream_count && s->map[i] >= 0) {
            AVStream *out = s->output->streams[s->map[i]];
            av_packet_rescale_ts(s->packet, s->input->streams[i]->time_base, out->time_base);
            s->packet->stream_index = out->index;
            s->packet->pos = -1;
            ret = av_write_frame(s->output, s->packet);
            avio_flush(s->sink);
            if (ret < 0 || s->sink->error < 0) s->terminal = ret < 0 ? ret : s->sink->error;
        }
        av_packet_unref(s->packet);
    }
    size_t take = FFMIN((size_t)size, s->length - s->position);
    memcpy(dst, s->bytes + s->position, take);
    s->position += take;
    return (int)take;
}

void tvm_broadcast_cancel(TVMBroadcast *s) {
    if (s) atomic_store(&s->cancelled, 1);
}

void tvm_broadcast_free(TVMBroadcast *s) {
    if (!s) return;
    tvm_broadcast_cancel(s);
    avformat_close_input(&s->input);
    if (s->output) { s->output->pb = NULL; avformat_free_context(s->output); }
    if (s->sink) { av_freep(&s->sink->buffer); avio_context_free(&s->sink); }
    av_packet_free(&s->packet);
    av_free(s->bytes); av_free(s->map); av_free(s->url); av_free(s->headers);
    av_free(s);
}
