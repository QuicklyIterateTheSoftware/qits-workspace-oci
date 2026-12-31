/*
 * ALSA external ioplug PCM plugin bridging libasound.so.2 ("default" -> plug -> qits)
 * to the loopback TCP QITS_AUDIO_BRIDGE server (qits-6089).
 *
 * - Capture (SND_PCM_STREAM_CAPTURE): dials QITS_AUDIO_BRIDGE and reads raw 16 kHz
 *   mono S16_LE PCM. pcm.!default wraps this plugin in `type plug` so applications
 *   requesting other sample rates, formats, or channel counts are converted automatically.
 * - Playback (SND_PCM_STREAM_PLAYBACK): supports 16000-48000 Hz mono S16_LE, performs
 *   the JETSKI-AUDIO/1 speaker rate=<N>\n -> JETSKI-AUDIO/1 OK\n handshake (3 s timeout),
 *   frames writes as 'A' + LE uint32 length + PCM (<= 32 KiB chunks), and emits 'C' +
 *   LE uint32 0 on stop/drop/pause/barge-in.
 * - Exposes real poll descriptors (socket + eventfd + monotonic timerfd for playback
 *   pacing) so SND_PCM_NONBLOCK + poll() clients (cpal 0.15.3 / alsa 0.9.1) wake cleanly
 *   without busy-spinning or spurious POLLERR.
 * - Fast-fails with -ENODEV / -EIO when QITS_AUDIO_BRIDGE is unset, invalid, unreachable,
 *   or detached (immediate 0-byte EOF).
 */
#define _GNU_SOURCE
#if defined(__PIC__) && !defined(PIC)
#define PIC 1 /* alsa/global.h gates dynamic SND_PCM_PLUGIN_SYMBOL on PIC, not __PIC__ */
#endif

#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/socket.h>
#include <sys/timerfd.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

#include <alsa/asoundlib.h>
#include <alsa/pcm_external.h>

#define QITS_BRIDGE_ENV "QITS_AUDIO_BRIDGE"
#define QITS_FRAME_BYTES 2U /* mono S16_LE */
#define QITS_CAPTURE_RATE 16000U
#define QITS_PLAYBACK_RATE_MIN 16000U
#define QITS_PLAYBACK_RATE_MAX 48000U
#define QITS_MAX_AUDIO_CHUNK 32768U /* <= 32 KiB per 'A' frame, matches AudioMaxPayload */
#define QITS_CAP_BUF_SIZE 131072U   /* matches max HW buffer bytes */
#define QITS_DIAL_TIMEOUT_MS 2000
#define QITS_HANDSHAKE_TIMEOUT_MS 3000
#define QITS_WRITE_TIMEOUT_MS 2000
#define QITS_CLEAR_TIMEOUT_MS 500
#define QITS_CAPTURE_DETACH_PROBE_MS 10
#define QITS_HELLO_LINE_MAX 1024

typedef struct {
	snd_pcm_ioplug_t io;

	char host[256];
	char port[16];

	int sock_fd;
	int wake_efd;
	int timer_fd;
	int wake_armed;

	int running;
	int paused;
	int broken;
	int eof;
	int err;

	/* Playback state */
	unsigned int handshake_rate;
	int wrote_audio;
	uint64_t start_ns;
	uint64_t hw_base_frames;
	uint64_t hw_total;
	uint64_t last_reported_hw_total;
	uint64_t written_total;

	/* Capture state (writes directly into ALSA's pseudo-mmap ring buffer) */
	uint8_t odd_byte;
	int has_odd_byte;
} qits_pcm_t;

static uint64_t qits_now_ns(void)
{
	struct timespec ts;
	if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0)
		return 0;
	return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static int qits_remaining_ms(uint64_t deadline_ns)
{
	uint64_t now = qits_now_ns();
	if (now >= deadline_ns)
		return 0;
	uint64_t diff_ms = (deadline_ns - now + 999999ULL) / 1000000ULL;
	if (diff_ms > 60000ULL)
		return 60000;
	return (int)diff_ms;
}

static void qits_wake_set(qits_pcm_t *q, int armed)
{
	if (q->wake_efd < 0)
		return;
	if (armed) {
		if (!q->wake_armed) {
			uint64_t one = 1;
			ssize_t n = write(q->wake_efd, &one, sizeof(one));
			if (n == (ssize_t)sizeof(one) || (n < 0 && errno == EAGAIN))
				q->wake_armed = 1;
		}
	} else {
		if (q->wake_armed) {
			uint64_t val = 0;
			while (read(q->wake_efd, &val, sizeof(val)) > 0) {
			}
			q->wake_armed = 0;
		}
	}
}

static void qits_timer_disarm(qits_pcm_t *q)
{
	if (q->timer_fd < 0)
		return;
	struct itimerspec its;
	memset(&its, 0, sizeof(its));
	(void)timerfd_settime(q->timer_fd, 0, &its, NULL);
	uint64_t exp = 0;
	while (read(q->timer_fd, &exp, sizeof(exp)) > 0) {
	}
}

static void qits_timer_arm(qits_pcm_t *q, const snd_pcm_ioplug_t *io)
{
	if (q->timer_fd < 0 || io->rate == 0)
		return;
	snd_pcm_uframes_t period = io->period_size > 0 ? io->period_size : 160;
	uint64_t period_ns = ((uint64_t)period * 1000000000ULL) / (uint64_t)io->rate;
	if (period_ns < 1000000ULL)
		period_ns = 1000000ULL;
	if (period_ns > 500000000ULL)
		period_ns = 500000000ULL;

	struct itimerspec its;
	memset(&its, 0, sizeof(its));
	its.it_value.tv_sec = (time_t)(period_ns / 1000000000ULL);
	its.it_value.tv_nsec = (long)(period_ns % 1000000000ULL);
	its.it_interval = its.it_value;
	(void)timerfd_settime(q->timer_fd, 0, &its, NULL);
}

static void qits_close_socket(qits_pcm_t *q)
{
	if (q->sock_fd >= 0) {
		close(q->sock_fd);
		q->sock_fd = -1;
	}
	q->handshake_rate = 0;
}

static int qits_parse_addr(const char *raw, char *host_out, size_t host_cap,
			   char *port_out, size_t port_cap)
{
	if (!raw)
		return -ENODEV;

	while (*raw && isspace((unsigned char)*raw))
		raw++;
	size_t len = strlen(raw);
	while (len > 0 && isspace((unsigned char)raw[len - 1]))
		len--;
	if (len == 0)
		return -ENODEV;

	const char *host_start = raw;
	size_t host_len = 0;
	const char *port_start = NULL;
	size_t port_len = 0;

	if (raw[0] == '[') {
		const char *rb = memchr(raw, ']', len);
		if (!rb || rb == raw + 1)
			return -ENODEV;
		size_t rb_off = (size_t)(rb - raw);
		if (rb_off + 2 > len || raw[rb_off + 1] != ':')
			return -ENODEV;
		host_start = raw + 1;
		host_len = rb_off - 1;
		port_start = raw + rb_off + 2;
		port_len = len - (rb_off + 2);
	} else {
		const char *colon = NULL;
		for (size_t i = 0; i < len; i++) {
			if (raw[i] == ':') {
				if (colon != NULL)
					return -ENODEV; /* unbracketed IPv6 or extra colon */
				colon = raw + i;
			}
		}
		if (!colon || colon == raw)
			return -ENODEV;
		host_start = raw;
		host_len = (size_t)(colon - raw);
		port_start = colon + 1;
		port_len = len - host_len - 1;
	}

	if (host_len == 0 || host_len >= host_cap)
		return -ENODEV;
	if (port_len == 0 || port_len > 5 || port_len >= port_cap)
		return -ENODEV;

	unsigned long port_val = 0;
	for (size_t i = 0; i < port_len; i++) {
		unsigned char c = (unsigned char)port_start[i];
		if (!isdigit(c))
			return -ENODEV;
		port_val = port_val * 10UL + (unsigned long)(c - '0');
	}
	if (port_val < 1UL || port_val > 65535UL)
		return -ENODEV;

	memcpy(host_out, host_start, host_len);
	host_out[host_len] = '\0';
	memcpy(port_out, port_start, port_len);
	port_out[port_len] = '\0';
	return 0;
}

static int qits_dial_bridge(const char *host, const char *port)
{
	struct addrinfo hints;
	struct addrinfo *res = NULL;
	memset(&hints, 0, sizeof(hints));
	hints.ai_family = AF_UNSPEC;
	hints.ai_socktype = SOCK_STREAM;

	int gai = getaddrinfo(host, port, &hints, &res);
	if (gai != 0 || !res)
		return -ENODEV;

	uint64_t deadline = qits_now_ns() + (uint64_t)QITS_DIAL_TIMEOUT_MS * 1000000ULL;
	int last_err = -ENODEV;

	for (struct addrinfo *ai = res; ai != NULL; ai = ai->ai_next) {
		int fd = socket(ai->ai_family,
				ai->ai_socktype | SOCK_NONBLOCK | SOCK_CLOEXEC,
				ai->ai_protocol);
		if (fd < 0) {
			last_err = -errno;
			continue;
		}

		int one = 1;
		(void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

		int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
		if (rc == 0) {
			freeaddrinfo(res);
			return fd;
		}
		if (errno != EINPROGRESS) {
			last_err = (errno == ECONNREFUSED) ? -ENODEV : -EIO;
			close(fd);
			continue;
		}

		for (;;) {
			int rem = qits_remaining_ms(deadline);
			if (rem <= 0) {
				last_err = -EIO;
				close(fd);
				fd = -1;
				break;
			}
			struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
			int pr = poll(&pfd, 1, rem);
			if (pr < 0) {
				if (errno == EINTR)
					continue;
				last_err = -EIO;
				close(fd);
				fd = -1;
				break;
			}
			if (pr == 0) {
				last_err = -EIO;
				close(fd);
				fd = -1;
				break;
			}
			int so_err = 0;
			socklen_t so_len = sizeof(so_err);
			if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &so_len) < 0 ||
			    so_err != 0) {
				last_err = (so_err == ECONNREFUSED) ? -ENODEV : -EIO;
				close(fd);
				fd = -1;
				break;
			}
			freeaddrinfo(res);
			return fd;
		}
	}

	freeaddrinfo(res);
	return last_err;
}

static int qits_send_iov(int fd, struct iovec *iov, int iovcnt, uint64_t deadline_ns)
{
	int idx = 0;
	while (idx < iovcnt) {
		if (iov[idx].iov_len == 0) {
			idx++;
			continue;
		}
		struct msghdr msg;
		memset(&msg, 0, sizeof(msg));
		msg.msg_iov = &iov[idx];
		msg.msg_iovlen = (size_t)(iovcnt - idx);

		ssize_t n = sendmsg(fd, &msg, MSG_NOSIGNAL);
		if (n > 0) {
			size_t sent = (size_t)n;
			while (idx < iovcnt && sent >= iov[idx].iov_len) {
				sent -= iov[idx].iov_len;
				idx++;
			}
			if (idx < iovcnt && sent > 0) {
				iov[idx].iov_base = (uint8_t *)iov[idx].iov_base + sent;
				iov[idx].iov_len -= sent;
			}
			continue;
		}
		if (n < 0 && errno == EINTR)
			continue;
		if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
			int rem = qits_remaining_ms(deadline_ns);
			if (rem <= 0)
				return -EIO;
			struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
			int pr = poll(&pfd, 1, rem);
			if (pr < 0) {
				if (errno == EINTR)
					continue;
				return -EIO;
			}
			if (pr == 0 || (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)))
				return -EIO;
			continue;
		}
		return -EIO;
	}
	return 0;
}

static int qits_send_frame(int fd, uint8_t type, const void *payload, uint32_t len, int timeout_ms)
{
	uint8_t hdr[5];
	hdr[0] = type;
	hdr[1] = (uint8_t)(len & 0xffU);
	hdr[2] = (uint8_t)((len >> 8) & 0xffU);
	hdr[3] = (uint8_t)((len >> 16) & 0xffU);
	hdr[4] = (uint8_t)((len >> 24) & 0xffU);

	struct iovec iov[2];
	iov[0].iov_base = hdr;
	iov[0].iov_len = sizeof(hdr);
	int iovcnt = 1;
	if (len > 0 && payload != NULL) {
		iov[1].iov_base = (void *)payload;
		iov[1].iov_len = len;
		iovcnt = 2;
	}

	uint64_t deadline = qits_now_ns() + (uint64_t)timeout_ms * 1000000ULL;
	return qits_send_iov(fd, iov, iovcnt, deadline);
}

static int qits_playback_handshake(int fd, unsigned int rate)
{
	char hello[64];
	int hlen = snprintf(hello, sizeof(hello), "JETSKI-AUDIO/1 speaker rate=%u\n", rate);
	if (hlen <= 0 || (size_t)hlen >= sizeof(hello))
		return -EINVAL;

	uint64_t deadline = qits_now_ns() + (uint64_t)QITS_HANDSHAKE_TIMEOUT_MS * 1000000ULL;
	struct iovec iov = { .iov_base = hello, .iov_len = (size_t)hlen };
	if (qits_send_iov(fd, &iov, 1, deadline) < 0)
		return -EIO;

	char line[QITS_HELLO_LINE_MAX];
	size_t pos = 0;
	for (;;) {
		char ch = 0;
		ssize_t n = recv(fd, &ch, 1, MSG_DONTWAIT);
		if (n == 1) {
			if (ch == '\n') {
				if (pos > 0 && line[pos - 1] == '\r')
					pos--;
				line[pos] = '\0';
				break;
			}
			if (pos + 1 >= sizeof(line))
				return -EIO;
			line[pos++] = ch;
			continue;
		}
		if (n == 0)
			return -EIO; /* immediate EOF / detached bridge */
		if (errno == EINTR)
			continue;
		if (errno == EAGAIN || errno == EWOULDBLOCK) {
			int rem = qits_remaining_ms(deadline);
			if (rem <= 0)
				return -EIO;
			struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
			int pr = poll(&pfd, 1, rem);
			if (pr < 0) {
				if (errno == EINTR)
					continue;
				return -EIO;
			}
			if (pr == 0)
				return -EIO;
			if (pfd.revents & (POLLERR | POLLNVAL))
				return -EIO;
			continue;
		}
		return -EIO;
	}

	if (strcmp(line, "JETSKI-AUDIO/1 OK") != 0)
		return -EIO;
	return 0;
}

static int qits_socket_still_open(int fd, int allow_readable_data)
{
	if (fd < 0)
		return 0;
	struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
	int pr = poll(&pfd, 1, 0);
	if (pr < 0)
		return 0;
	if (pr == 0)
		return 1;
	if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))
		return 0;
	if (pfd.revents & POLLIN) {
		char b = 0;
		ssize_t n = recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT);
		if (n == 0)
			return 0;
		if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
			return 0;
		if (n > 0 && !allow_readable_data)
			return 0; /* unexpected peer bytes (e.g. JETSKI-AUDIO/1 ERR) */
	}
	return 1;
}

static int qits_capture_detach_probe(int fd)
{
	struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
	int pr;
	do {
		pr = poll(&pfd, 1, QITS_CAPTURE_DETACH_PROBE_MS);
	} while (pr < 0 && errno == EINTR);

	if (pr < 0)
		return -EIO;
	if (pr == 0)
		return 0; /* open and waiting for first mic chunk */
	if (pfd.revents & (POLLERR | POLLNVAL))
		return -EIO;
	if (pfd.revents & (POLLIN | POLLHUP)) {
		char b = 0;
		ssize_t n = recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT);
		if (n == 0)
			return -EIO; /* detached bridge closed immediately */
		if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
			return -EIO;
	}
	return 0;
}

static snd_pcm_uframes_t qits_capture_unread_frames(const snd_pcm_ioplug_t *io)
{
	const qits_pcm_t *q = io->private_data;
	snd_pcm_uframes_t reported_unread = snd_pcm_ioplug_avail(io, io->hw_ptr, io->appl_ptr);
	uint64_t pending = (q->hw_total > q->last_reported_hw_total)
				   ? (q->hw_total - q->last_reported_hw_total)
				   : 0;
	uint64_t total = (uint64_t)reported_unread + pending;
	if (total > (uint64_t)io->buffer_size)
		total = (uint64_t)io->buffer_size;
	return (snd_pcm_uframes_t)total;
}

static void qits_capture_update_wake(snd_pcm_ioplug_t *io)
{
	qits_pcm_t *q = io->private_data;
	snd_pcm_uframes_t unread_frames = qits_capture_unread_frames(io);
	snd_pcm_uframes_t thresh = io->period_size > 0 ? io->period_size : 1;

	if (q->broken || (q->eof && unread_frames == 0))
		qits_wake_set(q, 1);
	else if (q->running && !q->paused &&
		 (unread_frames >= thresh || (q->eof && unread_frames > 0)))
		qits_wake_set(q, 1);
	else
		qits_wake_set(q, 0);
}

static void qits_capture_write_ring(snd_pcm_ioplug_t *io, uint64_t hw_total,
				    const uint8_t *pcm_bytes, snd_pcm_uframes_t frames)
{
	const snd_pcm_channel_area_t *areas = snd_pcm_ioplug_mmap_areas(io);
	if (!areas || frames == 0 || io->buffer_size == 0)
		return;

	uint8_t *dst_base = (uint8_t *)areas[0].addr + (areas[0].first / 8U);
	size_t stride = areas[0].step / 8U;
	snd_pcm_uframes_t pos = (snd_pcm_uframes_t)(hw_total % (uint64_t)io->buffer_size);

	if (stride == QITS_FRAME_BYTES) {
		snd_pcm_uframes_t first = io->buffer_size - pos;
		if (first > frames)
			first = frames;
		memcpy(dst_base + pos * QITS_FRAME_BYTES, pcm_bytes, first * QITS_FRAME_BYTES);
		if (frames > first) {
			memcpy(dst_base, pcm_bytes + first * QITS_FRAME_BYTES,
			       (frames - first) * QITS_FRAME_BYTES);
		}
	} else {
		for (snd_pcm_uframes_t i = 0; i < frames; i++) {
			snd_pcm_uframes_t idx = (pos + i) % io->buffer_size;
			memcpy(dst_base + idx * stride, pcm_bytes + i * QITS_FRAME_BYTES,
			       QITS_FRAME_BYTES);
		}
	}
}

static void qits_capture_pump(snd_pcm_ioplug_t *io)
{
	qits_pcm_t *q = io->private_data;
	if (q->broken || q->eof || q->sock_fd < 0 || !q->running || q->paused ||
	    io->buffer_size == 0) {
		qits_capture_update_wake(io);
		return;
	}

	/*
	 * Keep unread frames strictly < buffer_size so pointer() (hw_total % buffer_size)
	 * never wraps by an exact multiple of buffer_size in a single update.
	 */
	snd_pcm_uframes_t max_frames = (io->buffer_size > 1) ? (io->buffer_size - 1) : 1;
	uint8_t tmp[4096];

	for (;;) {
		snd_pcm_uframes_t unread = qits_capture_unread_frames(io);
		if (unread >= max_frames)
			break;

		snd_pcm_uframes_t room_frames = max_frames - unread;
		size_t room_bytes = (size_t)room_frames * QITS_FRAME_BYTES;
		if (q->has_odd_byte && room_bytes > 0)
			room_bytes--;
		size_t max_recv = sizeof(tmp) - (q->has_odd_byte ? 1U : 0U);
		if (room_bytes > max_recv)
			room_bytes = max_recv;
		if (room_bytes == 0)
			break;

		size_t prefix = 0;
		if (q->has_odd_byte) {
			tmp[0] = q->odd_byte;
			prefix = 1;
		}

		ssize_t n = recv(q->sock_fd, tmp + prefix, room_bytes, MSG_DONTWAIT);
		if (n > 0) {
			size_t total_bytes = prefix + (size_t)n;
			snd_pcm_uframes_t got_frames =
				(snd_pcm_uframes_t)(total_bytes / QITS_FRAME_BYTES);
			if (got_frames > 0) {
				qits_capture_write_ring(io, q->hw_total, tmp, got_frames);
				q->hw_total += (uint64_t)got_frames;
			}
			if ((total_bytes % QITS_FRAME_BYTES) != 0) {
				q->odd_byte = tmp[total_bytes - 1U];
				q->has_odd_byte = 1;
			} else {
				q->has_odd_byte = 0;
			}
			continue;
		}
		if (n == 0) {
			q->eof = 1;
			break;
		}
		if (errno == EINTR)
			continue;
		if (errno == EAGAIN || errno == EWOULDBLOCK)
			break;
		q->broken = 1;
		q->err = -EIO;
		break;
	}

	qits_capture_update_wake(io);
}

static void qits_playback_check_peer(qits_pcm_t *q)
{
	if (q->broken || q->sock_fd < 0)
		return;
	char tmp[64];
	ssize_t n = recv(q->sock_fd, tmp, sizeof(tmp), MSG_DONTWAIT);
	if (n == 0) {
		q->broken = 1;
		q->err = -EIO;
	} else if (n > 0) {
		/* After OK\n, the speaker peer only sends JETSKI-AUDIO/1 ERR ...\n. */
		q->broken = 1;
		q->err = -EIO;
	} else if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
		q->broken = 1;
		q->err = -EIO;
	}
}

static void qits_playback_send_slice(qits_pcm_t *q, const snd_pcm_channel_area_t *areas,
				     snd_pcm_uframes_t pos, snd_pcm_uframes_t frames)
{
	const uint8_t *base = (const uint8_t *)areas[0].addr + (areas[0].first / 8U);
	size_t stride = areas[0].step / 8U;
	snd_pcm_uframes_t remaining = frames;

	if (stride == QITS_FRAME_BYTES) {
		while (remaining > 0) {
			snd_pcm_uframes_t max_frames = QITS_MAX_AUDIO_CHUNK / QITS_FRAME_BYTES;
			snd_pcm_uframes_t chunk_frames =
				remaining < max_frames ? remaining : max_frames;
			uint32_t chunk_bytes = (uint32_t)(chunk_frames * QITS_FRAME_BYTES);
			if (qits_send_frame(q->sock_fd, 'A',
					    base + pos * QITS_FRAME_BYTES,
					    chunk_bytes, QITS_WRITE_TIMEOUT_MS) < 0) {
				q->broken = 1;
				q->err = -EIO;
				qits_wake_set(q, 1);
				return;
			}
			pos += chunk_frames;
			remaining -= chunk_frames;
		}
		return;
	}

	uint8_t tmp[QITS_MAX_AUDIO_CHUNK];
	snd_pcm_uframes_t max_frames = sizeof(tmp) / QITS_FRAME_BYTES;
	while (remaining > 0) {
		snd_pcm_uframes_t chunk_frames =
			remaining < max_frames ? remaining : max_frames;
		for (snd_pcm_uframes_t i = 0; i < chunk_frames; i++) {
			memcpy(tmp + i * QITS_FRAME_BYTES,
			       base + (pos + i) * stride,
			       QITS_FRAME_BYTES);
		}
		uint32_t chunk_bytes = (uint32_t)(chunk_frames * QITS_FRAME_BYTES);
		if (qits_send_frame(q->sock_fd, 'A', tmp, chunk_bytes,
				    QITS_WRITE_TIMEOUT_MS) < 0) {
			q->broken = 1;
			q->err = -EIO;
			qits_wake_set(q, 1);
			return;
		}
		pos += chunk_frames;
		remaining -= chunk_frames;
	}
}

static void qits_playback_flush_ring(snd_pcm_ioplug_t *io)
{
	qits_pcm_t *q = io->private_data;
	if (q->broken || q->sock_fd < 0 || io->buffer_size == 0)
		return;

	const snd_pcm_channel_area_t *areas = snd_pcm_ioplug_mmap_areas(io);
	if (!areas)
		return;

	snd_pcm_uframes_t hw_avail = snd_pcm_ioplug_hw_avail(io, io->hw_ptr, io->appl_ptr);
	uint64_t app_total = q->last_reported_hw_total + (uint64_t)hw_avail;
	if (app_total <= q->written_total)
		return;

	uint64_t to_send = app_total - q->written_total;
	if (to_send > (uint64_t)io->buffer_size)
		to_send = (uint64_t)io->buffer_size;

	snd_pcm_uframes_t pos = (snd_pcm_uframes_t)(q->written_total % (uint64_t)io->buffer_size);
	snd_pcm_uframes_t frames = (snd_pcm_uframes_t)to_send;
	snd_pcm_uframes_t first = io->buffer_size - pos;
	if (first > frames)
		first = frames;

	qits_playback_send_slice(q, areas, pos, first);
	if (q->broken)
		return;
	if (frames > first) {
		qits_playback_send_slice(q, areas, 0, frames - first);
		if (q->broken)
			return;
	}

	q->written_total += to_send;
	q->wrote_audio = 1;
}

static void qits_playback_update_hw(snd_pcm_ioplug_t *io)
{
	qits_pcm_t *q = io->private_data;
	if (!q->running || q->paused || io->rate == 0 || io->buffer_size == 0)
		return;

	uint64_t now = qits_now_ns();
	uint64_t elapsed_ns = (now > q->start_ns) ? (now - q->start_ns) : 0;
	uint64_t advanced = (elapsed_ns * (uint64_t)io->rate) / 1000000000ULL;
	uint64_t target = q->hw_base_frames + advanced;

	if (target > q->written_total) {
		target = q->written_total;
		q->hw_base_frames = target;
		q->start_ns = now;
	}

	/*
	 * Keep hw_total - last_reported_hw_total strictly < buffer_size so
	 * pointer() never wraps by a full buffer_size in a single step.
	 */
	uint64_t max_step = q->last_reported_hw_total +
			    (uint64_t)((io->buffer_size > 1) ? (io->buffer_size - 1) : 1);
	if (target > max_step) {
		target = max_step;
		q->hw_base_frames = target;
		q->start_ns = now;
	}

	if (target > q->hw_total)
		q->hw_total = target;
}

static snd_pcm_uframes_t qits_playback_avail_frames(const snd_pcm_ioplug_t *io)
{
	const qits_pcm_t *q = io->private_data;
	uint64_t queued = (q->written_total > q->hw_total)
				  ? (q->written_total - q->hw_total)
				  : 0;
	if (queued >= (uint64_t)io->buffer_size)
		return 0;
	return (snd_pcm_uframes_t)((uint64_t)io->buffer_size - queued);
}

static void qits_playback_update_wake(snd_pcm_ioplug_t *io)
{
	qits_pcm_t *q = io->private_data;
	if (q->broken) {
		qits_wake_set(q, 1);
		return;
	}
	if (q->paused) {
		qits_wake_set(q, 0);
		return;
	}
	snd_pcm_uframes_t avail = qits_playback_avail_frames(io);
	snd_pcm_uframes_t thresh = io->period_size > 0 ? io->period_size : 1;
	qits_wake_set(q, avail >= thresh);
}

/* ---- ALSA ioplug callbacks ------------------------------------------------------------------ */

static int qits_prepare(snd_pcm_ioplug_t *io)
{
	qits_pcm_t *q = io->private_data;
	qits_timer_disarm(q);
	qits_wake_set(q, 0);

	q->running = 0;
	q->paused = 0;
	q->broken = 0;
	q->eof = 0;
	q->err = 0;
	q->hw_base_frames = 0;
	q->hw_total = 0;
	q->last_reported_hw_total = 0;
	q->written_total = 0;
	q->odd_byte = 0;
	q->has_odd_byte = 0;

	if (io->stream == SND_PCM_STREAM_PLAYBACK) {
		if (q->sock_fd >= 0 &&
		    (q->handshake_rate != io->rate || !qits_socket_still_open(q->sock_fd, 0))) {
			qits_close_socket(q);
		}
		if (q->sock_fd < 0) {
			int fd = qits_dial_bridge(q->host, q->port);
			if (fd < 0) {
				q->broken = 1;
				q->err = fd;
				return fd;
			}
			int err = qits_playback_handshake(fd, io->rate);
			if (err < 0) {
				close(fd);
				q->broken = 1;
				q->err = err;
				return err;
			}
			q->sock_fd = fd;
			q->handshake_rate = io->rate;
		}
		q->wrote_audio = 0;
		qits_playback_update_wake(io);
		return 0;
	}

	/* Capture stream */
	if (q->sock_fd >= 0 && !qits_socket_still_open(q->sock_fd, 1))
		qits_close_socket(q);

	if (q->sock_fd < 0) {
		int fd = qits_dial_bridge(q->host, q->port);
		if (fd < 0) {
			q->broken = 1;
			q->err = fd;
			return fd;
		}
		int err = qits_capture_detach_probe(fd);
		if (err < 0) {
			close(fd);
			q->broken = 1;
			q->err = err;
			return err;
		}
		q->sock_fd = fd;
	}
	return 0;
}

static int qits_start(snd_pcm_ioplug_t *io)
{
	qits_pcm_t *q = io->private_data;
	if (q->broken || q->sock_fd < 0)
		return q->err < 0 ? q->err : -EIO;

	q->running = 1;
	q->paused = 0;

	if (io->stream == SND_PCM_STREAM_PLAYBACK) {
		qits_playback_flush_ring(io);
		if (q->broken)
			return q->err < 0 ? q->err : -EIO;
		q->start_ns = qits_now_ns();
		q->hw_base_frames = q->hw_total;
		qits_timer_arm(q, io);
		qits_playback_update_wake(io);
	} else {
		qits_capture_pump(io);
	}
	return 0;
}

static int qits_stop(snd_pcm_ioplug_t *io)
{
	qits_pcm_t *q = io->private_data;
	qits_timer_disarm(q);
	qits_wake_set(q, 0);

	if (io->stream == SND_PCM_STREAM_PLAYBACK) {
		qits_playback_flush_ring(io);
		if ((q->running || q->wrote_audio) && q->sock_fd >= 0 && !q->broken) {
			if (qits_send_frame(q->sock_fd, 'C', NULL, 0, QITS_CLEAR_TIMEOUT_MS) < 0) {
				q->broken = 1;
				q->err = -EIO;
			}
			q->wrote_audio = 0;
		}
	}

	q->running = 0;
	q->paused = 0;
	return 0;
}

static int qits_pause(snd_pcm_ioplug_t *io, int enable)
{
	qits_pcm_t *q = io->private_data;
	if (io->stream == SND_PCM_STREAM_PLAYBACK) {
		if (enable) {
			qits_playback_flush_ring(io);
			qits_playback_update_hw(io);
			qits_timer_disarm(q);
			qits_wake_set(q, 0);
			q->paused = 1;
			if (q->sock_fd >= 0 && !q->broken) {
				if (qits_send_frame(q->sock_fd, 'C', NULL, 0,
						    QITS_CLEAR_TIMEOUT_MS) < 0) {
					q->broken = 1;
					q->err = -EIO;
					return -EIO;
				}
				q->wrote_audio = 0;
			}
		} else {
			q->paused = 0;
			q->start_ns = qits_now_ns();
			q->hw_base_frames = q->hw_total;
			if (q->running) {
				qits_timer_arm(q, io);
				qits_playback_update_wake(io);
			}
		}
		return 0;
	}

	q->paused = enable ? 1 : 0;
	qits_capture_update_wake(io);
	return 0;
}

static snd_pcm_sframes_t qits_pointer(snd_pcm_ioplug_t *io)
{
	qits_pcm_t *q = io->private_data;
	if (io->buffer_size == 0)
		return 0;

	if (io->stream == SND_PCM_STREAM_PLAYBACK) {
		qits_playback_check_peer(q);
		qits_playback_flush_ring(io);
		if (q->broken)
			return -ENODEV;
		qits_playback_update_hw(io);
		qits_playback_update_wake(io);
		q->last_reported_hw_total = q->hw_total;
		return (snd_pcm_sframes_t)(q->hw_total % io->buffer_size);
	}

	/* Capture */
	if (q->running && !q->paused)
		qits_capture_pump(io);
	if (q->broken)
		return -ENODEV;
	if (q->eof && qits_capture_unread_frames(io) == 0) {
		q->broken = 1;
		q->err = -ENODEV;
		return -ENODEV;
	}
	q->last_reported_hw_total = q->hw_total;
	return (snd_pcm_sframes_t)(q->hw_total % io->buffer_size);
}

static int qits_delay(snd_pcm_ioplug_t *io, snd_pcm_sframes_t *delayp)
{
	qits_pcm_t *q = io->private_data;
	if (io->stream == SND_PCM_STREAM_PLAYBACK) {
		qits_playback_check_peer(q);
		qits_playback_flush_ring(io);
		if (q->broken)
			return q->err < 0 ? q->err : -EIO;
		qits_playback_update_hw(io);
		uint64_t queued = (q->written_total > q->hw_total)
					  ? (q->written_total - q->hw_total)
					  : 0;
		*delayp = (snd_pcm_sframes_t)queued;
		return 0;
	}

	if (q->running && !q->paused)
		qits_capture_pump(io);
	if (q->broken)
		return q->err < 0 ? q->err : -EIO;
	*delayp = (snd_pcm_sframes_t)qits_capture_unread_frames(io);
	return 0;
}

static int qits_poll_descriptors_count(snd_pcm_ioplug_t *io)
{
	qits_pcm_t *q = io->private_data;
	if (io->stream == SND_PCM_STREAM_PLAYBACK)
		return (q->sock_fd >= 0) ? 3 : 2;
	return (q->sock_fd >= 0) ? 2 : 1;
}

static int qits_poll_descriptors(snd_pcm_ioplug_t *io, struct pollfd *pfd, unsigned int space)
{
	qits_pcm_t *q = io->private_data;
	unsigned int idx = 0;

	if (io->stream == SND_PCM_STREAM_PLAYBACK) {
		unsigned int need = (q->sock_fd >= 0) ? 3U : 2U;
		if (space < need)
			return -EINVAL;
		pfd[idx].fd = q->timer_fd;
		pfd[idx].events = POLLIN;
		pfd[idx].revents = 0;
		idx++;
		pfd[idx].fd = q->wake_efd;
		pfd[idx].events = POLLIN;
		pfd[idx].revents = 0;
		idx++;
		if (q->sock_fd >= 0) {
			pfd[idx].fd = q->sock_fd;
			pfd[idx].events = POLLIN;
			pfd[idx].revents = 0;
			idx++;
		}
		return (int)idx;
	}

	unsigned int need = (q->sock_fd >= 0) ? 2U : 1U;
	if (space < need)
		return -EINVAL;
	if (q->sock_fd >= 0) {
		pfd[idx].fd = q->sock_fd;
		pfd[idx].events = POLLIN;
		pfd[idx].revents = 0;
		idx++;
	}
	pfd[idx].fd = q->wake_efd;
	pfd[idx].events = POLLIN;
	pfd[idx].revents = 0;
	idx++;
	return (int)idx;
}

static int qits_poll_revents(snd_pcm_ioplug_t *io, struct pollfd *pfd,
			     unsigned int nfds, unsigned short *revents)
{
	qits_pcm_t *q = io->private_data;
	*revents = 0;

	for (unsigned int i = 0; i < nfds; i++) {
		if (pfd[i].revents & POLLNVAL) {
			q->broken = 1;
			q->err = -EIO;
		}
	}

	if (io->stream == SND_PCM_STREAM_PLAYBACK) {
		if (q->timer_fd >= 0) {
			uint64_t exp = 0;
			while (read(q->timer_fd, &exp, sizeof(exp)) > 0) {
			}
		}
		qits_playback_check_peer(q);
		qits_playback_flush_ring(io);
		if (q->broken) {
			qits_wake_set(q, 1);
			*revents = POLLERR;
			return 0;
		}
		qits_playback_update_hw(io);
		qits_playback_update_wake(io);
		snd_pcm_uframes_t avail = qits_playback_avail_frames(io);
		snd_pcm_uframes_t thresh = io->period_size > 0 ? io->period_size : 1;
		if (!q->paused && avail >= thresh)
			*revents = POLLOUT;
		return 0;
	}

	/* Capture */
	if (q->running && !q->paused)
		qits_capture_pump(io);
	snd_pcm_uframes_t unread_frames = qits_capture_unread_frames(io);
	snd_pcm_uframes_t thresh = io->period_size > 0 ? io->period_size : 1;

	if (q->broken || (q->eof && unread_frames == 0)) {
		q->broken = 1;
		if (q->err == 0)
			q->err = -EIO;
		qits_wake_set(q, 1);
		*revents = POLLERR;
	} else if (q->running && !q->paused &&
		   (unread_frames >= thresh || (q->eof && unread_frames > 0))) {
		*revents = POLLIN;
	}
	return 0;
}

static int qits_close(snd_pcm_ioplug_t *io)
{
	qits_pcm_t *q = io->private_data;
	if (!q)
		return 0;
	qits_close_socket(q);
	if (q->timer_fd >= 0) {
		close(q->timer_fd);
		q->timer_fd = -1;
	}
	if (q->wake_efd >= 0) {
		close(q->wake_efd);
		q->wake_efd = -1;
	}
	io->private_data = NULL;
	free(q);
	return 0;
}

static const snd_pcm_ioplug_callback_t qits_callback = {
	.start = qits_start,
	.stop = qits_stop,
	.pointer = qits_pointer,
	.close = qits_close,
	.prepare = qits_prepare,
	.pause = qits_pause,
	.delay = qits_delay,
	.poll_descriptors_count = qits_poll_descriptors_count,
	.poll_descriptors = qits_poll_descriptors,
	.poll_revents = qits_poll_revents,
};

static int qits_set_hw_constraints(qits_pcm_t *q, snd_pcm_stream_t stream)
{
	static const unsigned int access_list[] = {
		SND_PCM_ACCESS_MMAP_INTERLEAVED,
		SND_PCM_ACCESS_RW_INTERLEAVED,
	};
	static const unsigned int format_list[] = {
		SND_PCM_FORMAT_S16_LE,
	};
	int err;

	err = snd_pcm_ioplug_set_param_list(&q->io, SND_PCM_IOPLUG_HW_ACCESS,
					    (unsigned int)(sizeof(access_list) / sizeof(access_list[0])),
					    access_list);
	if (err < 0)
		return err;

	err = snd_pcm_ioplug_set_param_list(&q->io, SND_PCM_IOPLUG_HW_FORMAT,
					    (unsigned int)(sizeof(format_list) / sizeof(format_list[0])),
					    format_list);
	if (err < 0)
		return err;

	err = snd_pcm_ioplug_set_param_minmax(&q->io, SND_PCM_IOPLUG_HW_CHANNELS, 1, 1);
	if (err < 0)
		return err;

	if (stream == SND_PCM_STREAM_CAPTURE) {
		err = snd_pcm_ioplug_set_param_minmax(&q->io, SND_PCM_IOPLUG_HW_RATE,
						      QITS_CAPTURE_RATE, QITS_CAPTURE_RATE);
	} else {
		err = snd_pcm_ioplug_set_param_minmax(&q->io, SND_PCM_IOPLUG_HW_RATE,
						      QITS_PLAYBACK_RATE_MIN,
						      QITS_PLAYBACK_RATE_MAX);
	}
	if (err < 0)
		return err;

	err = snd_pcm_ioplug_set_param_minmax(&q->io, SND_PCM_IOPLUG_HW_PERIOD_BYTES,
					      320, QITS_MAX_AUDIO_CHUNK);
	if (err < 0)
		return err;

	err = snd_pcm_ioplug_set_param_minmax(&q->io, SND_PCM_IOPLUG_HW_PERIODS, 2, 64);
	if (err < 0)
		return err;

	err = snd_pcm_ioplug_set_param_minmax(&q->io, SND_PCM_IOPLUG_HW_BUFFER_BYTES,
					      640, QITS_CAP_BUF_SIZE);
	if (err < 0)
		return err;

	return 0;
}

SND_PCM_PLUGIN_DEFINE_FUNC(qits)
{
	(void)root;

	snd_config_iterator_t i, next;
	snd_config_for_each(i, next, conf) {
		snd_config_t *n = snd_config_iterator_entry(i);
		const char *id = NULL;
		if (snd_config_get_id(n, &id) < 0)
			continue;
		if (strcmp(id, "comment") == 0 ||
		    strcmp(id, "type") == 0 ||
		    strcmp(id, "hint") == 0)
			continue;
		SNDERR("Unknown field %s", id);
		return -EINVAL;
	}

	char host[256];
	char port[16];
	int err = qits_parse_addr(getenv(QITS_BRIDGE_ENV), host, sizeof(host), port, sizeof(port));
	if (err < 0)
		return err;

	qits_pcm_t *q = calloc(1, sizeof(*q));
	if (!q)
		return -ENOMEM;

	q->sock_fd = -1;
	q->wake_efd = -1;
	q->timer_fd = -1;
	snprintf(q->host, sizeof(q->host), "%s", host);
	snprintf(q->port, sizeof(q->port), "%s", port);

	q->wake_efd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
	if (q->wake_efd < 0) {
		err = -errno;
		free(q);
		return err;
	}

	if (stream == SND_PCM_STREAM_PLAYBACK) {
		q->timer_fd = timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC);
		if (q->timer_fd < 0) {
			err = -errno;
			close(q->wake_efd);
			free(q);
			return err;
		}
	}

	q->io.version = SND_PCM_IOPLUG_VERSION;
	q->io.name = "QITS Audio Bridge PCM";
#ifdef SND_PCM_IOPLUG_FLAG_MONOTONIC
	q->io.flags = SND_PCM_IOPLUG_FLAG_MONOTONIC;
#endif
	q->io.mmap_rw = 1;
	q->io.callback = &qits_callback;
	q->io.private_data = q;

	err = snd_pcm_ioplug_create(&q->io, name, stream, mode);
	if (err < 0) {
		qits_close(&q->io);
		return err;
	}

	err = qits_set_hw_constraints(q, stream);
	if (err < 0) {
		snd_pcm_ioplug_delete(&q->io);
		return err;
	}

	*pcmp = q->io.pcm;
	return 0;
}

SND_PCM_PLUGIN_SYMBOL(qits);
