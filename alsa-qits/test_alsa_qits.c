/*
 * Offline real-libasound.so.2 integration test for libasound_module_pcm_qits.so
 * and /etc/asound.conf (qits-6089).
 *
 * Exercises:
 *   1. snd_device_name_hint(-1, "pcm", ...) lists "default" ("QITS Audio Bridge").
 *   2. Unset / invalid QITS_AUDIO_BRIDGE fast-fails with -ENODEV.
 *   3. Detached QITS_AUDIO_BRIDGE (immediate 0-byte EOF) fast-fails (< 500 ms).
 *   4. Playback JETSKI-AUDIO/1 ERR handshake fast-fails.
 *   5. Concurrent capture (16 kHz mono S16_LE) + playback (24 kHz mono S16_LE)
 *      using SND_PCM_NONBLOCK + poll() + snd_pcm_readi/writei + pause/drop 'C'
 *      barge-in frames against a loopback mock QITS_AUDIO_BRIDGE TCP server,
 *      including odd-byte TCP split reassembly and > 32 KiB playback chunking.
 *   6. Automatic plug resampling (48 kHz capture over "default" -> 16 kHz qits).
 *   7. Mid-stream capture detach delivers buffered frames then cleanly reports -EIO.
 */
#define _GNU_SOURCE

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <alsa/asoundlib.h>

#define CHECK(cond, msg)                                                                           \
	do {                                                                                       \
		if (!(cond)) {                                                                     \
			fprintf(stderr, "FAIL [%s:%d]: %s\n", __FILE__, __LINE__, (msg));          \
			exit(1);                                                                   \
		}                                                                                  \
	} while (0)

#define CHECK_ALSA(expr, msg)                                                                      \
	do {                                                                                       \
		int _e = (int)(expr);                                                              \
		if (_e < 0) {                                                                      \
			fprintf(stderr, "FAIL [%s:%d]: %s: %s (%d)\n", __FILE__, __LINE__, (msg),  \
				snd_strerror(_e), _e);                                             \
			exit(1);                                                                   \
		}                                                                                  \
	} while (0)

static uint64_t now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000L);
}

static int listen_loopback(uint16_t *port_out)
{
	int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
	CHECK(fd >= 0, "socket");
	int one = 1;
	(void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

	struct sockaddr_in addr;
	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
	addr.sin_port = 0;

	CHECK(bind(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0, "bind");
	CHECK(listen(fd, 16) == 0, "listen");

	socklen_t len = sizeof(addr);
	CHECK(getsockname(fd, (struct sockaddr *)&addr, &len) == 0, "getsockname");
	*port_out = ntohs(addr.sin_port);
	return fd;
}

static int write_all_fd(int fd, const void *buf, size_t len)
{
	const uint8_t *p = (const uint8_t *)buf;
	while (len > 0) {
		ssize_t n = send(fd, p, len, MSG_NOSIGNAL);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		p += n;
		len -= (size_t)n;
	}
	return 0;
}

static int read_exact_fd(int fd, void *buf, size_t len)
{
	uint8_t *p = (uint8_t *)buf;
	while (len > 0) {
		ssize_t n = recv(fd, p, len, 0);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (n == 0)
			return 0;
		p += n;
		len -= (size_t)n;
	}
	return 1;
}

/* ---- Detached server (accept + immediate close) --------------------------------------------- */

typedef struct {
	int listen_fd;
	volatile int stop;
} simple_server_t;

static void *detached_server_thread(void *arg)
{
	simple_server_t *srv = (simple_server_t *)arg;
	while (!srv->stop) {
		struct pollfd pfd = { .fd = srv->listen_fd, .events = POLLIN };
		if (poll(&pfd, 1, 50) <= 0)
			continue;
		int c = accept(srv->listen_fd, NULL, NULL);
		if (c >= 0)
			close(c);
	}
	return NULL;
}

/* ---- ERR handshake server ------------------------------------------------------------------- */

static void *err_handshake_server_thread(void *arg)
{
	simple_server_t *srv = (simple_server_t *)arg;
	while (!srv->stop) {
		struct pollfd pfd = { .fd = srv->listen_fd, .events = POLLIN };
		if (poll(&pfd, 1, 50) <= 0)
			continue;
		int c = accept(srv->listen_fd, NULL, NULL);
		if (c < 0)
			continue;
		char buf[256];
		ssize_t n = recv(c, buf, sizeof(buf), 0);
		(void)n;
		const char *reply = "JETSKI-AUDIO/1 ERR device busy\n";
		(void)write_all_fd(c, reply, strlen(reply));
		close(c);
	}
	return NULL;
}

/* ---- Full concurrent mock QITS_AUDIO_BRIDGE server ------------------------------------------ */

typedef struct {
	int listen_fd;
	volatile int stop;
	int close_capture_after_frames;

	pthread_mutex_t mu;
	char playback_hello[128];
	uint8_t *playback_pcm;
	size_t playback_pcm_len;
	size_t playback_pcm_cap;
	int playback_audio_frames;
	size_t playback_max_chunk_bytes;
	int playback_clear_frames;
	int playback_bad_frames;
	int capture_conns;
	int playback_conns;
} mock_bridge_t;

typedef struct {
	mock_bridge_t *bridge;
	int fd;
} conn_arg_t;

static void *mock_conn_thread(void *arg)
{
	conn_arg_t *ca = (conn_arg_t *)arg;
	mock_bridge_t *b = ca->bridge;
	int fd = ca->fd;
	free(ca);

	/* Classify connection: wait briefly for JETSKI-AUDIO/1 speaker hello. */
	struct pollfd pfd = { .fd = fd, .events = POLLIN };
	int pr = poll(&pfd, 1, 80);
	if (pr > 0 && (pfd.revents & POLLIN)) {
		char hello[128];
		size_t pos = 0;
		while (pos + 1 < sizeof(hello)) {
			char ch = 0;
			ssize_t n = recv(fd, &ch, 1, 0);
			if (n <= 0) {
				close(fd);
				return NULL;
			}
			hello[pos++] = ch;
			if (ch == '\n')
				break;
		}
		hello[pos] = '\0';

		pthread_mutex_lock(&b->mu);
		b->playback_conns++;
		snprintf(b->playback_hello, sizeof(b->playback_hello), "%s", hello);
		pthread_mutex_unlock(&b->mu);

		const char *ok = "JETSKI-AUDIO/1 OK\n";
		if (write_all_fd(fd, ok, strlen(ok)) != 0) {
			close(fd);
			return NULL;
		}

		/* Read framed 'A' / 'C' records until EOF. */
		for (;;) {
			uint8_t hdr[5];
			int r = read_exact_fd(fd, hdr, sizeof(hdr));
			if (r <= 0)
				break;
			uint32_t len = (uint32_t)hdr[1] |
				       ((uint32_t)hdr[2] << 8) |
				       ((uint32_t)hdr[3] << 16) |
				       ((uint32_t)hdr[4] << 24);
			if (hdr[0] == 'C') {
				pthread_mutex_lock(&b->mu);
				if (len == 0)
					b->playback_clear_frames++;
				else
					b->playback_bad_frames++;
				pthread_mutex_unlock(&b->mu);
				continue;
			}
			if (hdr[0] == 'A' && len > 0 && len <= 1048576U) {
				uint8_t *payload = malloc(len);
				if (!payload)
					break;
				if (read_exact_fd(fd, payload, len) != 1) {
					free(payload);
					break;
				}
				pthread_mutex_lock(&b->mu);
				b->playback_audio_frames++;
				if (len > b->playback_max_chunk_bytes)
					b->playback_max_chunk_bytes = len;
				if (b->playback_pcm_len + len > b->playback_pcm_cap) {
					size_t ncap = (b->playback_pcm_cap + len) * 2U;
					if (ncap < 65536U)
						ncap = 65536U;
					uint8_t *nb = realloc(b->playback_pcm, ncap);
					if (nb) {
						b->playback_pcm = nb;
						b->playback_pcm_cap = ncap;
					}
				}
				if (b->playback_pcm && b->playback_pcm_len + len <= b->playback_pcm_cap) {
					memcpy(b->playback_pcm + b->playback_pcm_len, payload, len);
					b->playback_pcm_len += len;
				}
				pthread_mutex_unlock(&b->mu);
				free(payload);
				continue;
			}
			pthread_mutex_lock(&b->mu);
			b->playback_bad_frames++;
			pthread_mutex_unlock(&b->mu);
			break;
		}
		close(fd);
		return NULL;
	}

	/* Capture stream: send deterministic 16 kHz mono S16_LE ramp with odd-byte splits. */
	pthread_mutex_lock(&b->mu);
	b->capture_conns++;
	int max_frames = b->close_capture_after_frames;
	pthread_mutex_unlock(&b->mu);

	int total_frames = (max_frames > 0) ? max_frames : 1600;
	int16_t *samples = malloc((size_t)total_frames * sizeof(int16_t));
	if (!samples) {
		close(fd);
		return NULL;
	}
	for (int i = 0; i < total_frames; i++)
		samples[i] = (int16_t)((i * 37) - 12000);

	const uint8_t *raw = (const uint8_t *)samples;
	size_t total_bytes = (size_t)total_frames * sizeof(int16_t);
	/* Deliberately use odd chunk sizes (319, 321, ...) to exercise odd-byte reassembly. */
	size_t off = 0;
	int step = 0;
	while (off < total_bytes && !b->stop) {
		size_t chunk = (step % 2 == 0) ? 319U : 321U;
		if (chunk > total_bytes - off)
			chunk = total_bytes - off;
		if (write_all_fd(fd, raw + off, chunk) != 0)
			break;
		off += chunk;
		step++;
		usleep(4000);
	}
	free(samples);

	if (max_frames > 0) {
		/* Close immediately after burst for mid-stream detach test. */
		close(fd);
		return NULL;
	}

	/* Keep open until client closes or server stops. */
	while (!b->stop) {
		struct pollfd cp = { .fd = fd, .events = POLLIN };
		if (poll(&cp, 1, 50) > 0) {
			char sink[16];
			if (recv(fd, sink, sizeof(sink), MSG_DONTWAIT) <= 0)
				break;
		}
	}
	close(fd);
	return NULL;
}

static void *mock_bridge_accept_thread(void *arg)
{
	mock_bridge_t *b = (mock_bridge_t *)arg;
	while (!b->stop) {
		struct pollfd pfd = { .fd = b->listen_fd, .events = POLLIN };
		if (poll(&pfd, 1, 50) <= 0)
			continue;
		int c = accept(b->listen_fd, NULL, NULL);
		if (c < 0)
			continue;
		int one = 1;
		(void)setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
		conn_arg_t *ca = malloc(sizeof(*ca));
		if (!ca) {
			close(c);
			continue;
		}
		ca->bridge = b;
		ca->fd = c;
		pthread_t tid;
		if (pthread_create(&tid, NULL, mock_conn_thread, ca) == 0) {
			pthread_detach(tid);
		} else {
			free(ca);
			close(c);
		}
	}
	return NULL;
}

/* ---- Helper: configure PCM like cpal 0.15.3 ------------------------------------------------- */

static void configure_pcm(snd_pcm_t *pcm, unsigned int rate, snd_pcm_uframes_t period_size,
			  snd_pcm_uframes_t buffer_size)
{
	snd_pcm_hw_params_t *hw = NULL;
	CHECK_ALSA(snd_pcm_hw_params_malloc(&hw), "hw_params_malloc");
	CHECK_ALSA(snd_pcm_hw_params_any(pcm, hw), "hw_params_any");
	CHECK_ALSA(snd_pcm_hw_params_set_access(pcm, hw, SND_PCM_ACCESS_RW_INTERLEAVED),
		   "set_access");
	CHECK_ALSA(snd_pcm_hw_params_set_format(pcm, hw, SND_PCM_FORMAT_S16_LE), "set_format");
	CHECK_ALSA(snd_pcm_hw_params_set_channels(pcm, hw, 1), "set_channels");
	CHECK_ALSA(snd_pcm_hw_params_set_rate(pcm, hw, rate, 0), "set_rate");
	snd_pcm_uframes_t p = period_size;
	CHECK_ALSA(snd_pcm_hw_params_set_period_size_near(pcm, hw, &p, NULL),
		   "set_period_size_near");
	snd_pcm_uframes_t b = buffer_size;
	CHECK_ALSA(snd_pcm_hw_params_set_buffer_size_near(pcm, hw, &b), "set_buffer_size_near");
	CHECK_ALSA(snd_pcm_hw_params(pcm, hw), "snd_pcm_hw_params");
	snd_pcm_hw_params_free(hw);

	snd_pcm_sw_params_t *sw = NULL;
	CHECK_ALSA(snd_pcm_sw_params_malloc(&sw), "sw_params_malloc");
	CHECK_ALSA(snd_pcm_sw_params_current(pcm, sw), "sw_params_current");
	CHECK_ALSA(snd_pcm_sw_params_set_avail_min(pcm, sw, p), "set_avail_min");
	CHECK_ALSA(snd_pcm_sw_params_set_tstamp_mode(pcm, sw, SND_PCM_TSTAMP_ENABLE),
		   "set_tstamp_mode");
	CHECK_ALSA(snd_pcm_sw_params_set_tstamp_type(pcm, sw, SND_PCM_TSTAMP_TYPE_MONOTONIC),
		   "set_tstamp_type");
	CHECK_ALSA(snd_pcm_sw_params(pcm, sw), "snd_pcm_sw_params");
	snd_pcm_sw_params_free(sw);
}

static int poll_pcm_once(snd_pcm_t *pcm, int timeout_ms, unsigned short *revents_out)
{
	int count = snd_pcm_poll_descriptors_count(pcm);
	CHECK(count > 0 && count <= 8, "poll_descriptors_count in 1..8");
	struct pollfd pfds[8];
	int got = snd_pcm_poll_descriptors(pcm, pfds, (unsigned int)count);
	CHECK(got == count, "poll_descriptors returned expected count");

	int pr = poll(pfds, (nfds_t)count, timeout_ms);
	if (pr < 0)
		return -errno;
	if (pr == 0) {
		*revents_out = 0;
		return 0;
	}
	unsigned short rev = 0;
	CHECK_ALSA(snd_pcm_poll_descriptors_revents(pcm, pfds, (unsigned int)count, &rev),
		   "poll_descriptors_revents");
	*revents_out = rev;
	return 1;
}

/* ---- Tests ---------------------------------------------------------------------------------- */

static void test_device_hints(void)
{
	void **hints = NULL;
	CHECK_ALSA(snd_device_name_hint(-1, "pcm", &hints), "snd_device_name_hint");
	CHECK(hints != NULL, "hints non-null");

	int found_default = 0;
	int found_desc = 0;
	for (void **h = hints; *h != NULL; h++) {
		char *name = snd_device_name_get_hint(*h, "NAME");
		char *desc = snd_device_name_get_hint(*h, "DESC");
		if (name && strcmp(name, "default") == 0) {
			found_default = 1;
			if (desc && strstr(desc, "QITS Audio Bridge") != NULL)
				found_desc = 1;
		}
		free(name);
		free(desc);
	}
	snd_device_name_free_hint(hints);

	CHECK(found_default, "default PCM listed in snd_device_name_hint");
	CHECK(found_desc, "default PCM description mentions QITS Audio Bridge");
	printf("ok    snd_device_name_hint lists default (QITS Audio Bridge)\n");
}

static void test_unset_and_invalid_env(void)
{
	snd_pcm_t *pcm = NULL;

	unsetenv("QITS_AUDIO_BRIDGE");
	int rc = snd_pcm_open(&pcm, "default", SND_PCM_STREAM_CAPTURE, SND_PCM_NONBLOCK);
	CHECK(rc == -ENODEV, "unset QITS_AUDIO_BRIDGE capture returns -ENODEV");
	rc = snd_pcm_open(&pcm, "default", SND_PCM_STREAM_PLAYBACK, SND_PCM_NONBLOCK);
	CHECK(rc == -ENODEV, "unset QITS_AUDIO_BRIDGE playback returns -ENODEV");

	const char *bad_vals[] = { "", "   ", "not-host-port", "127.0.0.1:0", "127.0.0.1:99999",
				   ":1234", "127.0.0.1:abc" };
	for (size_t i = 0; i < sizeof(bad_vals) / sizeof(bad_vals[0]); i++) {
		setenv("QITS_AUDIO_BRIDGE", bad_vals[i], 1);
		rc = snd_pcm_open(&pcm, "default", SND_PCM_STREAM_CAPTURE, SND_PCM_NONBLOCK);
		CHECK(rc == -ENODEV, "invalid QITS_AUDIO_BRIDGE capture returns -ENODEV");
	}
	printf("ok    unset and invalid QITS_AUDIO_BRIDGE fast-fail with -ENODEV\n");
}

static void test_detached_bridge_fast_fail(void)
{
	uint16_t port = 0;
	simple_server_t srv = { .listen_fd = listen_loopback(&port), .stop = 0 };
	pthread_t tid;
	CHECK(pthread_create(&tid, NULL, detached_server_thread, &srv) == 0, "create detached srv");

	char addr[64];
	snprintf(addr, sizeof(addr), "127.0.0.1:%u", port);
	setenv("QITS_AUDIO_BRIDGE", addr, 1);

	/* Playback detached must fail fast (not 3 s timeout). */
	uint64_t t0 = now_ms();
	snd_pcm_t *pb = NULL;
	CHECK_ALSA(snd_pcm_open(&pb, "default", SND_PCM_STREAM_PLAYBACK, SND_PCM_NONBLOCK),
		   "open detached playback");
	snd_pcm_hw_params_t *hw = NULL;
	CHECK_ALSA(snd_pcm_hw_params_malloc(&hw), "hw malloc");
	CHECK_ALSA(snd_pcm_hw_params_any(pb, hw), "hw any");
	CHECK_ALSA(snd_pcm_hw_params_set_access(pb, hw, SND_PCM_ACCESS_RW_INTERLEAVED), "access");
	CHECK_ALSA(snd_pcm_hw_params_set_format(pb, hw, SND_PCM_FORMAT_S16_LE), "format");
	CHECK_ALSA(snd_pcm_hw_params_set_channels(pb, hw, 1), "channels");
	CHECK_ALSA(snd_pcm_hw_params_set_rate(pb, hw, 24000, 0), "rate");
	int rc = snd_pcm_hw_params(pb, hw);
	uint64_t dt = now_ms() - t0;
	snd_pcm_hw_params_free(hw);
	snd_pcm_close(pb);
	CHECK(rc == -EIO || rc == -ENODEV, "detached playback fails with -EIO/-ENODEV");
	CHECK(dt < 500, "detached playback fails in < 500 ms");

	/* Capture detached must fail fast (< 500 ms). */
	t0 = now_ms();
	snd_pcm_t *cap = NULL;
	CHECK_ALSA(snd_pcm_open(&cap, "default", SND_PCM_STREAM_CAPTURE, SND_PCM_NONBLOCK),
		   "open detached capture");
	CHECK_ALSA(snd_pcm_hw_params_malloc(&hw), "hw malloc");
	CHECK_ALSA(snd_pcm_hw_params_any(cap, hw), "hw any");
	CHECK_ALSA(snd_pcm_hw_params_set_access(cap, hw, SND_PCM_ACCESS_RW_INTERLEAVED), "access");
	CHECK_ALSA(snd_pcm_hw_params_set_format(cap, hw, SND_PCM_FORMAT_S16_LE), "format");
	CHECK_ALSA(snd_pcm_hw_params_set_channels(cap, hw, 1), "channels");
	CHECK_ALSA(snd_pcm_hw_params_set_rate(cap, hw, 16000, 0), "rate");
	rc = snd_pcm_hw_params(cap, hw);
	if (rc == 0) {
		/* If FIN arrived just after prepare, start + poll/readi must fail immediately. */
		rc = snd_pcm_start(cap);
		if (rc == 0) {
			unsigned short rev = 0;
			int pr = poll_pcm_once(cap, 300, &rev);
			CHECK(pr > 0, "detached capture poll wakes");
			int16_t buf[160];
			rc = (int)snd_pcm_readi(cap, buf, 160);
		}
	}
	dt = now_ms() - t0;
	snd_pcm_hw_params_free(hw);
	snd_pcm_close(cap);
	CHECK(rc == -EIO || rc == -ENODEV, "detached capture fails with -EIO/-ENODEV");
	CHECK(dt < 500, "detached capture fails in < 500 ms");

	srv.stop = 1;
	pthread_join(tid, NULL);
	close(srv.listen_fd);
	printf("ok    detached QITS_AUDIO_BRIDGE fast-fails for capture and playback\n");
}

static void test_playback_err_handshake(void)
{
	uint16_t port = 0;
	simple_server_t srv = { .listen_fd = listen_loopback(&port), .stop = 0 };
	pthread_t tid;
	CHECK(pthread_create(&tid, NULL, err_handshake_server_thread, &srv) == 0, "create err srv");

	char addr[64];
	snprintf(addr, sizeof(addr), "127.0.0.1:%u", port);
	setenv("QITS_AUDIO_BRIDGE", addr, 1);

	snd_pcm_t *pb = NULL;
	CHECK_ALSA(snd_pcm_open(&pb, "default", SND_PCM_STREAM_PLAYBACK, SND_PCM_NONBLOCK),
		   "open err playback");
	snd_pcm_hw_params_t *hw = NULL;
	CHECK_ALSA(snd_pcm_hw_params_malloc(&hw), "hw malloc");
	CHECK_ALSA(snd_pcm_hw_params_any(pb, hw), "hw any");
	CHECK_ALSA(snd_pcm_hw_params_set_access(pb, hw, SND_PCM_ACCESS_RW_INTERLEAVED), "access");
	CHECK_ALSA(snd_pcm_hw_params_set_format(pb, hw, SND_PCM_FORMAT_S16_LE), "format");
	CHECK_ALSA(snd_pcm_hw_params_set_channels(pb, hw, 1), "channels");
	CHECK_ALSA(snd_pcm_hw_params_set_rate(pb, hw, 24000, 0), "rate");
	int rc = snd_pcm_hw_params(pb, hw);
	snd_pcm_hw_params_free(hw);
	snd_pcm_close(pb);
	CHECK(rc == -EIO, "JETSKI-AUDIO/1 ERR fails with -EIO");

	srv.stop = 1;
	pthread_join(tid, NULL);
	close(srv.listen_fd);
	printf("ok    playback JETSKI-AUDIO/1 ERR fails cleanly with -EIO\n");
}

static void test_concurrent_capture_and_playback(void)
{
	uint16_t port = 0;
	mock_bridge_t b;
	memset(&b, 0, sizeof(b));
	b.listen_fd = listen_loopback(&port);
	pthread_mutex_init(&b.mu, NULL);

	pthread_t tid;
	CHECK(pthread_create(&tid, NULL, mock_bridge_accept_thread, &b) == 0, "create mock bridge");

	char addr[64];
	snprintf(addr, sizeof(addr), "127.0.0.1:%u", port);
	setenv("QITS_AUDIO_BRIDGE", addr, 1);

	/* Open BOTH capture and playback concurrently with SND_PCM_NONBLOCK. */
	snd_pcm_t *cap = NULL;
	snd_pcm_t *pb = NULL;
	CHECK_ALSA(snd_pcm_open(&cap, "default", SND_PCM_STREAM_CAPTURE, SND_PCM_NONBLOCK),
		   "open capture");
	CHECK_ALSA(snd_pcm_open(&pb, "default", SND_PCM_STREAM_PLAYBACK, SND_PCM_NONBLOCK),
		   "open playback");

	configure_pcm(cap, 16000, 320, 1280);
	configure_pcm(pb, 24000, 480, 1920);

	CHECK_ALSA(snd_pcm_prepare(cap), "prepare capture");
	CHECK_ALSA(snd_pcm_prepare(pb), "prepare playback");
	CHECK_ALSA(snd_pcm_start(cap), "start capture");
	CHECK_ALSA(snd_pcm_start(pb), "start playback");

	/* Playback: poll() -> POLLOUT, write 2 periods (960 frames = 1920 bytes), pause -> 'C',
	 * resume, write 1 more period (480 frames), then drop -> 'C'. */
	int16_t pb_data[1440];
	for (int i = 0; i < 1440; i++)
		pb_data[i] = (int16_t)(i * 19 - 5000);

	unsigned short rev = 0;
	CHECK(poll_pcm_once(pb, 1000, &rev) > 0, "playback initial poll wakes");
	CHECK((rev & POLLERR) == 0, "playback initial poll has no POLLERR");
	CHECK((rev & POLLOUT) != 0, "playback initial poll reports POLLOUT");

	snd_pcm_sframes_t written = snd_pcm_writei(pb, pb_data, 960);
	CHECK(written == 960, "playback wrote 960 frames");

	/* Pause (barge-in clear 'C'). */
	CHECK_ALSA(snd_pcm_pause(pb, 1), "playback pause(1)");
	CHECK_ALSA(snd_pcm_pause(pb, 0), "playback pause(0)");

	/* Wait for playback poll() to wake via timerfd/wake_efd and write remaining 480 frames. */
	uint64_t deadline = now_ms() + 1000;
	int pb_ready = 0;
	while (now_ms() < deadline) {
		rev = 0;
		int pr = poll_pcm_once(pb, 200, &rev);
		CHECK(pr >= 0, "playback poll ok");
		CHECK((rev & POLLERR) == 0, "playback poll no POLLERR");
		if (rev & POLLOUT) {
			pb_ready = 1;
			break;
		}
	}
	CHECK(pb_ready, "playback poll returned POLLOUT after resume");
	written = snd_pcm_writei(pb, pb_data + 960, 480);
	CHECK(written == 480, "playback wrote remaining 480 frames");

	/* Verify status/delay works (used by cpal). */
	snd_pcm_status_t *st = NULL;
	snd_pcm_status_alloca(&st);
	CHECK_ALSA(snd_pcm_status(pb, st), "playback snd_pcm_status");

	/* Capture: poll() -> POLLIN and read 1280 frames (4 periods), verifying every sample. */
	int16_t cap_got[1280];
	size_t cap_total = 0;
	deadline = now_ms() + 2000;
	while (cap_total < 1280 && now_ms() < deadline) {
		rev = 0;
		int pr = poll_pcm_once(cap, 300, &rev);
		CHECK(pr >= 0, "capture poll ok");
		CHECK((rev & POLLERR) == 0, "capture poll has no POLLERR");
		if (rev & POLLIN) {
			snd_pcm_sframes_t av = snd_pcm_avail(cap);
			CHECK(av > 0, "capture avail > 0 after POLLIN");
			size_t want = 1280 - cap_total;
			if ((size_t)av < want)
				want = (size_t)av;
			snd_pcm_sframes_t rd = snd_pcm_readi(cap, cap_got + cap_total, want);
			CHECK(rd > 0, "capture readi > 0");
			cap_total += (size_t)rd;
		}
	}
	CHECK(cap_total == 1280, "capture read all 1280 frames");
	for (int i = 0; i < 1280; i++) {
		int16_t expect = (int16_t)((i * 37) - 12000);
		if (cap_got[i] != expect) {
			fprintf(stderr, "FAIL: capture sample[%d] = %d, want %d\n", i, cap_got[i],
				expect);
			exit(1);
		}
	}

	/* Drop playback (emits second 'C' frame) and close both streams. */
	CHECK_ALSA(snd_pcm_drop(pb), "playback drop");
	snd_pcm_close(pb);
	snd_pcm_close(cap);

	/* Give mock server thread a moment to finish draining TCP close. */
	usleep(50000);

	pthread_mutex_lock(&b.mu);
	CHECK(b.capture_conns == 1, "mock saw 1 capture connection");
	CHECK(b.playback_conns == 1, "mock saw 1 playback connection");
	CHECK(strcmp(b.playback_hello, "JETSKI-AUDIO/1 speaker rate=24000\n") == 0,
	      "mock saw exact JETSKI-AUDIO/1 speaker rate=24000 hello");
	CHECK(b.playback_bad_frames == 0, "mock saw zero malformed playback frames");
	CHECK(b.playback_audio_frames >= 2, "mock saw >= 2 'A' audio frames");
	CHECK(b.playback_max_chunk_bytes <= 32768U, "playback 'A' chunk <= 32 KiB");
	CHECK(b.playback_clear_frames >= 2, "mock saw >= 2 'C' clear frames (pause + drop)");
	CHECK(b.playback_pcm_len == sizeof(pb_data), "mock received exact playback byte count");
	CHECK(memcmp(b.playback_pcm, pb_data, sizeof(pb_data)) == 0,
	      "mock received exact playback PCM bytes");
	pthread_mutex_unlock(&b.mu);

	/* Also verify plug automatic resampling (48 kHz capture -> 16 kHz qits). */
	snd_pcm_t *cap48 = NULL;
	CHECK_ALSA(snd_pcm_open(&cap48, "default", SND_PCM_STREAM_CAPTURE, SND_PCM_NONBLOCK),
		   "open 48kHz resampled capture");
	configure_pcm(cap48, 48000, 960, 3840);
	CHECK_ALSA(snd_pcm_prepare(cap48), "prepare 48kHz capture");
	CHECK_ALSA(snd_pcm_start(cap48), "start 48kHz capture");
	int16_t resampled[960];
	size_t got48 = 0;
	deadline = now_ms() + 2000;
	while (got48 < 960 && now_ms() < deadline) {
		rev = 0;
		int pr = poll_pcm_once(cap48, 300, &rev);
		CHECK(pr >= 0, "48kHz capture poll ok");
		CHECK((rev & POLLERR) == 0, "48kHz capture poll no POLLERR");
		if (rev & POLLIN) {
			snd_pcm_sframes_t rd =
				snd_pcm_readi(cap48, resampled + got48, 960 - got48);
			if (rd > 0)
				got48 += (size_t)rd;
		}
	}
	CHECK(got48 == 960, "48kHz resampled capture read 960 frames via plug");
	snd_pcm_close(cap48);

	/* Also verify > 32 KiB playback write is split into <= 32 KiB 'A' frames. */
	snd_pcm_t *pb_big = NULL;
	CHECK_ALSA(snd_pcm_open(&pb_big, "default", SND_PCM_STREAM_PLAYBACK, SND_PCM_NONBLOCK),
		   "open large playback");
	configure_pcm(pb_big, 48000, 4096, 32768);
	CHECK_ALSA(snd_pcm_prepare(pb_big), "prepare large playback");
	CHECK_ALSA(snd_pcm_start(pb_big), "start large playback");
	static int16_t big_pcm[20000]; /* 40000 bytes > 32768 */
	for (int i = 0; i < 20000; i++)
		big_pcm[i] = (int16_t)(i - 10000);
	snd_pcm_sframes_t big_w = snd_pcm_writei(pb_big, big_pcm, 20000);
	CHECK(big_w == 20000, "large playback wrote 20000 frames");
	CHECK_ALSA(snd_pcm_drop(pb_big), "drop large playback");
	snd_pcm_close(pb_big);
	usleep(50000);
	pthread_mutex_lock(&b.mu);
	CHECK(b.playback_bad_frames == 0, "large playback zero malformed frames");
	CHECK(b.playback_max_chunk_bytes <= 32768U, "large playback chunked to <= 32 KiB");
	CHECK(b.playback_pcm_len == sizeof(pb_data) + sizeof(big_pcm),
	      "large playback exact total PCM bytes");
	CHECK(memcmp(b.playback_pcm + sizeof(pb_data), big_pcm, sizeof(big_pcm)) == 0,
	      "large playback exact PCM contents");
	pthread_mutex_unlock(&b.mu);

	b.stop = 1;
	pthread_join(tid, NULL);
	close(b.listen_fd);
	free(b.playback_pcm);
	pthread_mutex_destroy(&b.mu);
	printf("ok    concurrent capture + playback, JETSKI-AUDIO/1 'A'/'C' framing, <= 32 KiB chunking, and 48 kHz plug resampling\n");
}

static void test_midstream_capture_detach(void)
{
	uint16_t port = 0;
	mock_bridge_t b;
	memset(&b, 0, sizeof(b));
	b.listen_fd = listen_loopback(&port);
	b.close_capture_after_frames = 320;
	pthread_mutex_init(&b.mu, NULL);

	pthread_t tid;
	CHECK(pthread_create(&tid, NULL, mock_bridge_accept_thread, &b) == 0,
	      "create midstream detach bridge");

	char addr[64];
	snprintf(addr, sizeof(addr), "127.0.0.1:%u", port);
	setenv("QITS_AUDIO_BRIDGE", addr, 1);

	snd_pcm_t *cap = NULL;
	CHECK_ALSA(snd_pcm_open(&cap, "default", SND_PCM_STREAM_CAPTURE, SND_PCM_NONBLOCK),
		   "open midstream capture");
	configure_pcm(cap, 16000, 320, 1280);
	CHECK_ALSA(snd_pcm_prepare(cap), "prepare midstream capture");
	CHECK_ALSA(snd_pcm_start(cap), "start midstream capture");

	int16_t buf[320];
	size_t total = 0;
	int saw_err = 0;
	uint64_t deadline = now_ms() + 1500;
	while (now_ms() < deadline) {
		unsigned short rev = 0;
		int pr = poll_pcm_once(cap, 200, &rev);
		CHECK(pr >= 0, "midstream poll ok");
		if (rev & POLLERR) {
			snd_pcm_sframes_t av = snd_pcm_avail(cap);
			CHECK(av == -ENODEV || av == -EIO || av == -EPIPE,
			      "midstream detach reports -ENODEV/-EIO/-EPIPE");
			saw_err = 1;
			break;
		}
		if (rev & POLLIN) {
			snd_pcm_sframes_t rd = snd_pcm_readi(cap, buf, 320);
			if (rd == -ENODEV || rd == -EIO || rd == -EPIPE) {
				saw_err = 1;
				break;
			}
			if (rd > 0)
				total += (size_t)rd;
		}
	}
	snd_pcm_close(cap);
	CHECK(total == 320, "midstream detach delivered all 320 frames before EOF");
	CHECK(saw_err, "midstream detach reported POLLERR / disconnect error after EOF");

	b.stop = 1;
	pthread_join(tid, NULL);
	close(b.listen_fd);
	pthread_mutex_destroy(&b.mu);
	printf("ok    mid-stream capture detach drains buffered frames then reports disconnect error\n");
}

int main(void)
{
	test_device_hints();
	test_unset_and_invalid_env();
	test_detached_bridge_fast_fail();
	test_playback_err_handshake();
	test_concurrent_capture_and_playback();
	test_midstream_capture_detach();
	printf("test-alsa-qits: all passed\n");
	return 0;
}
