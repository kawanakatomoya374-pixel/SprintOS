/* Module `media`: FFmpeg (libavformat / libavcodec / libswscale / libswresample, built static against musl by tools/build_ffmpeg.sh) behind a few calls, so that a
 * user process can play almost any audio or video file and decode still images (WebP among them).
 *
 *   media.open(data, max_w, max_h) -> handle         data: typed.u8 with the whole file; video comes out scaled to fit max_w x max_h (aspect kept, even sides)
 *   media.info(h) -> [duration_ms, video_w, video_h, fps_x1000, has_audio, rate, channels, out_w, out_h, has_video]
 *   media.names(h) -> "video codec / audio codec / container"
 *   media.next(h, vbuf, abuf) -> [kind, pts_ms, bytes]   kind 0: end, 1: a video frame, 2: audio (48000 Hz stereo s16). vbuf and abuf are typed.u8, or an address in a shared segment (video up to out_w * out_h * 4 bytes, audio up to 65536)
 *   media.seek(h, ms)
 *   media.close(h)
 *   media.scale(rgba, sw, sh, out, dw, dh)   a still image (RGBA) scaled into out as canvas words
 * One handle is not for several threads (FFmpeg here is built without threads). */
#define SP_EMBED_INTERNAL 1
#include "sp.h"
#include "sprint.h"
#include "udev.h"
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef HAVE_FFMPEG
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libavutil/channel_layout.h>
#include <libswscale/swscale.h>
#include <libswresample/swresample.h>

#define MAX_H 4

typedef struct {
    int used;
    uint8_t *data;
    size_t size, pos;
    AVIOContext *io;
    AVFormatContext *fmt;
    AVCodecContext *vctx, *actx;
    int vidx, aidx;
    AVRational vtb, atb;
    AVFrame *frame;
    AVPacket *pkt;
    struct SwsContext *sws;
    SwrContext *swr;
    int out_w, out_h;
    int draining, eof, v_pending, a_pending;
} Media;

static Media g_m[MAX_H];

static int rd(void *opaque, uint8_t *buf, int n) {
    Media *m = opaque;
    if (m->pos >= m->size) return AVERROR_EOF;
    size_t k = m->size - m->pos < (size_t)n ? m->size - m->pos : (size_t)n;
    memcpy(buf, m->data + m->pos, k);
    m->pos += k;
    return (int)k;
}
static int64_t sk(void *opaque, int64_t off, int whence) {
    Media *m = opaque;
    if (whence == AVSEEK_SIZE) return (int64_t)m->size;
    whence &= ~AVSEEK_FORCE;
    int64_t np = whence == SEEK_SET ? off : whence == SEEK_CUR ? (int64_t)m->pos + off : (int64_t)m->size + off;
    if (np < 0 || (size_t)np > m->size) return -1;
    m->pos = (size_t)np;
    return np;
}

static void m_free(Media *m) {
    if (m->sws) sws_freeContext(m->sws);
    if (m->swr) swr_free(&m->swr);
    if (m->frame) av_frame_free(&m->frame);
    if (m->pkt) av_packet_free(&m->pkt);
    if (m->vctx) avcodec_free_context(&m->vctx);
    if (m->actx) avcodec_free_context(&m->actx);
    if (m->fmt) avformat_close_input(&m->fmt);
    if (m->io) {
        av_freep(&m->io->buffer);
        avio_context_free(&m->io);
    }
    free(m->data);
    memset(m, 0, sizeof *m);
}

static int open_codec(Media *m, int idx, AVCodecContext **out) {
    AVStream *st = m->fmt->streams[idx];
    const AVCodec *c = avcodec_find_decoder(st->codecpar->codec_id);
    if (!c) return -1;
    AVCodecContext *cc = avcodec_alloc_context3(c);
    if (!cc) return -1;
    avcodec_parameters_to_context(cc, st->codecpar);
    cc->thread_count = 1;
    if (avcodec_open2(cc, c, NULL) < 0) {
        avcodec_free_context(&cc);
        return -1;
    }
    *out = cc;
    return 0;
}

static SpStatus need_i(SpVM *vm, SpValue v, int64_t *out) {
    if (v.type != SP_T_INT) return sp_throw(vm, "TypeError", "media: expected an int");
    *out = v.as.i;
    return SP_OK;
}
static Media *get(SpVM *vm, SpValue v, SpStatus *st) {
    int64_t h;
    *st = need_i(vm, v, &h);
    if (*st != SP_OK) return NULL;
    if (h < 0 || h >= MAX_H || !g_m[h].used) {
        *st = sp_throw(vm, "ValueError", "media: no such handle");
        return NULL;
    }
    return &g_m[h];
}

static SpStatus m_open(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    unsigned char *d = typed_u8_data(argv[0]);
    if (!d) return sp_throw(vm, "TypeError", "media.open: expected a typed.u8");
    int64_t maxw, maxh;
    if (need_i(vm, argv[1], &maxw) != SP_OK || need_i(vm, argv[2], &maxh) != SP_OK) return SP_E_RUNTIME;
    size_t n = (size_t)typed_len(argv[0]);
    int h = -1;
    for (int i = 0; i < MAX_H; i++)
        if (!g_m[i].used) { h = i; break; }
    if (h < 0) return sp_throw(vm, "OSError", "media.open: too many open files");
    Media *m = &g_m[h];
    memset(m, 0, sizeof *m);
    m->used = 1;
    m->data = malloc(n ? n : 1);
    if (!m->data) { m_free(m); return sp_throw(vm, "MemoryError", "media.open: out of memory"); }
    memcpy(m->data, d, n);
    m->size = n;
    uint8_t *iobuf = av_malloc(32768);
    m->io = avio_alloc_context(iobuf, 32768, 0, m, rd, NULL, sk);
    m->fmt = avformat_alloc_context();
    if (!iobuf || !m->io || !m->fmt) { m_free(m); return sp_throw(vm, "MemoryError", "media.open: out of memory"); }
    m->fmt->pb = m->io;
    if (avformat_open_input(&m->fmt, "memory", NULL, NULL) < 0) { m_free(m); return sp_throw(vm, "ValueError", "media.open: not a media file"); }
    avformat_find_stream_info(m->fmt, NULL);
    m->vidx = av_find_best_stream(m->fmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    m->aidx = av_find_best_stream(m->fmt, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    if (m->vidx >= 0 && open_codec(m, m->vidx, &m->vctx) < 0) m->vidx = -1;
    if (m->aidx >= 0 && open_codec(m, m->aidx, &m->actx) < 0) m->aidx = -1;
    if (m->vidx < 0 && m->aidx < 0) { m_free(m); return sp_throw(vm, "ValueError", "media.open: nothing to play in this file"); }
    if (m->vidx >= 0) {
        m->vtb = m->fmt->streams[m->vidx]->time_base;
        int w = m->vctx->width, hh = m->vctx->height;
        double sc = 1.0;
        if (maxw > 0 && w > maxw) sc = (double)maxw / w;
        if (maxh > 0 && hh * sc > maxh) sc = (double)maxh / hh;
        m->out_w = ((int)(w * sc) + 1) & ~1;
        m->out_h = ((int)(hh * sc) + 1) & ~1;
        if (m->out_w < 2) m->out_w = 2;
        if (m->out_h < 2) m->out_h = 2;
    }
    if (m->aidx >= 0) m->atb = m->fmt->streams[m->aidx]->time_base;
    m->frame = av_frame_alloc();
    m->pkt = av_packet_alloc();
    *ret = sp_int(h);
    return SP_OK;
}

static SpStatus m_info(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    SpStatus st;
    Media *m = get(vm, argv[0], &st);
    if (!m) return st;
    int64_t v[10] = {0};
    v[0] = m->fmt->duration > 0 ? m->fmt->duration / 1000 : 0;
    if (m->vidx >= 0) {
        AVStream *s = m->fmt->streams[m->vidx];
        v[1] = m->vctx->width;
        v[2] = m->vctx->height;
        AVRational fr = s->avg_frame_rate.num ? s->avg_frame_rate : s->r_frame_rate;
        v[3] = fr.den ? (int64_t)(1000.0 * fr.num / fr.den) : 0;
        v[7] = m->out_w;
        v[8] = m->out_h;
        v[9] = 1;
    }
    if (m->aidx >= 0) {
        v[4] = 1;
        v[5] = m->actx->sample_rate;
        v[6] = m->actx->ch_layout.nb_channels;
    }
    st = sp_new_array(vm, 10, ret);
    if (st != SP_OK) return st;
    for (int i = 0; i < 10; i++) (void)sp_array_push(vm, *ret, sp_int(v[i]));
    return SP_OK;
}

static SpStatus m_names(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    SpStatus st;
    Media *m = get(vm, argv[0], &st);
    if (!m) return st;
    char b[200];
    int k = snprintf(b, sizeof b, "%s / %s / %s", m->vidx >= 0 ? m->vctx->codec->name : "-", m->aidx >= 0 ? m->actx->codec->name : "-", m->fmt->iformat->name);
    return sp_new_string(vm, b, (size_t)k, ret);
}

static int64_t to_ms(int64_t ts, AVRational tb) {
    if (ts == AV_NOPTS_VALUE) return -1;
    return av_rescale_q(ts, tb, (AVRational){1, 1000});
}

static SpStatus m_next(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    SpStatus st;
    Media *m = get(vm, argv[0], &st);
    if (!m) return st;
    /* the buffers are typed.u8, or an address (an int: a shared segment, so that a picture or a block of sound is written where its reader looks, with no copy) */
    unsigned char *vbuf = argv[1].type == SP_T_INT ? (unsigned char *)(uintptr_t)argv[1].as.i : typed_u8_data(argv[1]);
    unsigned char *abuf = argv[2].type == SP_T_INT ? (unsigned char *)(uintptr_t)argv[2].as.i : typed_u8_data(argv[2]);
    int64_t vcap = argv[1].type == SP_T_INT ? INT64_C(1) << 28 : typed_len(argv[1]);
    int64_t acap = argv[2].type == SP_T_INT ? 65536 : typed_len(argv[2]);
    int64_t out[3] = {0, 0, 0};
    for (;;) {
        if (m->v_pending) {
            int r = avcodec_receive_frame(m->vctx, m->frame);
            if (r == 0) {
                if (!vbuf) {                                   /* nobody wants the picture: the frame is dropped */
                    out[0] = 1;
                    out[1] = to_ms(m->frame->best_effort_timestamp, m->vtb);
                    av_frame_unref(m->frame);
                    break;
                }
                if (vcap < (int64_t)m->out_w * m->out_h * 4) return sp_throw(vm, "ValueError", "media.next: the video buffer is too small");
                m->sws = sws_getCachedContext(m->sws, m->frame->width, m->frame->height, (enum AVPixelFormat)m->frame->format, m->out_w, m->out_h, AV_PIX_FMT_BGR0, SWS_BILINEAR, NULL, NULL, NULL);
                uint8_t *dst[4] = {vbuf, NULL, NULL, NULL};
                int ls[4] = {m->out_w * 4, 0, 0, 0};
                sws_scale(m->sws, (const uint8_t *const *)m->frame->data, m->frame->linesize, 0, m->frame->height, dst, ls);
                out[0] = 1;
                out[1] = to_ms(m->frame->best_effort_timestamp, m->vtb);
                out[2] = (int64_t)m->out_w * m->out_h * 4;
                av_frame_unref(m->frame);
                break;
            }
            m->v_pending = 0;
            if (r == AVERROR_EOF) m->vidx = m->vidx;
        }
        if (m->a_pending) {
            int r = avcodec_receive_frame(m->actx, m->frame);
            if (r == 0) {
                if (!m->swr) {
                    AVChannelLayout stereo = AV_CHANNEL_LAYOUT_STEREO;
                    if (swr_alloc_set_opts2(&m->swr, &stereo, AV_SAMPLE_FMT_S16, 48000, &m->frame->ch_layout, (enum AVSampleFormat)m->frame->format, m->frame->sample_rate, 0, NULL) < 0 || swr_init(m->swr) < 0)
                        return sp_throw(vm, "ValueError", "media.next: cannot convert this audio");
                }
                if (!abuf) {                                   /* nobody plays the sound: the block is dropped */
                    out[0] = 2;
                    out[1] = to_ms(m->frame->best_effort_timestamp, m->atb);
                    av_frame_unref(m->frame);
                    break;
                }
                int max_out = (int)(acap / 4);
                if (max_out < 1024) return sp_throw(vm, "ValueError", "media.next: the audio buffer is too small");
                uint8_t *dst[1] = {abuf};
                int got = swr_convert(m->swr, dst, max_out, (const uint8_t **)m->frame->extended_data, m->frame->nb_samples);
                int64_t pts = to_ms(m->frame->best_effort_timestamp, m->atb);
                av_frame_unref(m->frame);
                if (got > 0) {
                    out[0] = 2;
                    out[1] = pts;
                    out[2] = (int64_t)got * 4;
                    break;
                }
                continue;
            }
            m->a_pending = 0;
        }
        if (m->eof) { out[0] = 0; break; }
        if (m->draining) {                                 /* the decoders have been told there is no more: what is left comes out, then the end */
            m->eof = 1;
            continue;
        }
        int r = av_read_frame(m->fmt, m->pkt);
        if (r < 0) {
            if (m->vctx) { avcodec_send_packet(m->vctx, NULL); m->v_pending = 1; }
            if (m->actx) { avcodec_send_packet(m->actx, NULL); m->a_pending = 1; }
            m->draining = 1;
            continue;
        }
        if (m->pkt->stream_index == m->vidx && m->vctx) {
            if (avcodec_send_packet(m->vctx, m->pkt) >= 0) m->v_pending = 1;
        } else if (m->pkt->stream_index == m->aidx && m->actx) {
            if (avcodec_send_packet(m->actx, m->pkt) >= 0) m->a_pending = 1;
        }
        av_packet_unref(m->pkt);
    }
    st = sp_new_array(vm, 3, ret);
    if (st != SP_OK) return st;
    for (int i = 0; i < 3; i++) (void)sp_array_push(vm, *ret, sp_int(out[i]));
    return SP_OK;
}

static SpStatus m_seek(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    SpStatus st;
    Media *m = get(vm, argv[0], &st);
    if (!m) return st;
    int64_t ms;
    if (need_i(vm, argv[1], &ms) != SP_OK) return SP_E_RUNTIME;
    av_seek_frame(m->fmt, -1, ms * 1000, AVSEEK_FLAG_BACKWARD);
    if (m->vctx) avcodec_flush_buffers(m->vctx);
    if (m->actx) avcodec_flush_buffers(m->actx);
    m->draining = m->eof = m->v_pending = m->a_pending = 0;
    *ret = sp_nil();
    return SP_OK;
}

/* media.scale(src, sw, sh, dst, dw, dh): src is typed.u8 RGBA (sw * sh * 4), dst receives dw * dh pixels as B, G, R, 0 (the words of a canvas), scaled smoothly */
static SpStatus m_scale(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    unsigned char *src = typed_u8_data(argv[0]);
    unsigned char *dst = typed_u8_data(argv[3]);
    int64_t v[4];
    if (!src || !dst) return sp_throw(vm, "TypeError", "media.scale: expected typed.u8 buffers");
    if (need_i(vm, argv[1], &v[0]) != SP_OK || need_i(vm, argv[2], &v[1]) != SP_OK || need_i(vm, argv[4], &v[2]) != SP_OK || need_i(vm, argv[5], &v[3]) != SP_OK) return SP_E_RUNTIME;
    if (v[0] < 1 || v[1] < 1 || v[2] < 1 || v[3] < 1 || typed_len(argv[0]) < v[0] * v[1] * 4 || typed_len(argv[3]) < v[2] * v[3] * 4) return sp_throw(vm, "ValueError", "media.scale: bad sizes");
    struct SwsContext *sc = sws_getContext((int)v[0], (int)v[1], AV_PIX_FMT_RGBA, (int)v[2], (int)v[3], AV_PIX_FMT_BGR0, (int)v[2] * 2 >= (int)v[0] ? SWS_BICUBIC : SWS_AREA, NULL, NULL, NULL);
    if (!sc) return sp_throw(vm, "MemoryError", "media.scale: out of memory");
    const uint8_t *sp[4] = {src, NULL, NULL, NULL};
    int sl[4] = {(int)v[0] * 4, 0, 0, 0};
    uint8_t *dp[4] = {dst, NULL, NULL, NULL};
    int dl[4] = {(int)v[2] * 4, 0, 0, 0};
    sws_scale(sc, sp, sl, 0, (int)v[1], dp, dl);
    sws_freeContext(sc);
    *ret = sp_nil();
    return SP_OK;
}

static SpStatus m_close(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    SpStatus st;
    Media *m = get(vm, argv[0], &st);
    if (!m) return st;
    m_free(m);
    *ret = sp_nil();
    return SP_OK;
}

static const SpNativeDesc media_fns[] = {
    {"open", 3, 3, 0, SP_NATIVE_ALLOCATES, m_open}, {"info", 1, 1, 0, SP_NATIVE_ALLOCATES, m_info}, {"names", 1, 1, 0, SP_NATIVE_ALLOCATES, m_names},
    {"next", 3, 3, 0, SP_NATIVE_ALLOCATES, m_next}, {"seek", 2, 2, 0, 0, m_seek}, {"close", 1, 1, 0, 0, m_close}, {"scale", 6, 6, 0, 0, m_scale},
};
#endif

#ifndef HAVE_FFMPEG
static SpStatus m_missing(SpVM *vm, int argc, const SpValue *argv, SpValue *ret) {
    (void)argc;
    (void)argv;
    (void)ret;
    return sp_throw(vm, "OSError", "media: this image was built without FFmpeg (tools/build_ffmpeg.sh)");
}
static const SpNativeDesc media_fns[] = {
    {"open", 3, 3, 0, 0, m_missing}, {"info", 1, 1, 0, 0, m_missing}, {"names", 1, 1, 0, 0, m_missing}, {"next", 3, 3, 0, 0, m_missing},
    {"seek", 2, 2, 0, 0, m_missing}, {"close", 1, 1, 0, 0, m_missing}, {"scale", 6, 6, 0, 0, m_missing},
};
#endif

int umedia_register(SpVM *vm) {
#ifdef HAVE_FFMPEG
    av_log_set_level(AV_LOG_ERROR);
#endif
    return (int)sp_register_module(vm, "media", media_fns, sizeof media_fns / sizeof media_fns[0]);
}
