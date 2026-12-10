/*
 * Evidence for the teardown order of the binding (docs/abstraction.md,
 * "Teardown order"). Plain C against rtc/rtc.h, no Haskell involved.
 *
 * Runs CYCLES connect, send, close cycles of two in-process peers, then
 * rtcCleanup, and prints how long rtcCleanup took. libdatachannel logs
 * "Cleanup timeout" after 10 s when usrsctp keeps a socket it never frees.
 *
 * MODE is a bit set selecting how handles are closed:
 *   0  rtcDeleteDataChannel, rtcDeletePeerConnection (what the binding does
 *      for peers)
 *   1  reset callbacks to NULL first
 *   2  rtcClosePeerConnection, wait for RTC_CLOSED, then delete
 *   4  rtcClose the channel and drain its queue before deleting (what the
 *      binding does for channels)
 *
 * Build and run from the development shell, in a network namespace with one
 * host address as the test runner uses:
 *
 *   cc -O1 -o cleanup-cycles test/native/cleanup-cycles.c -ldatachannel
 *   unshare --user --map-root-user --net sh -c '
 *     ip link set lo up; ip link add rtc0 type dummy
 *     ip addr add 192.0.2.1/32 dev rtc0; ip link set rtc0 up
 *     for k in $(seq 1 30); do ./cleanup-cycles 100 2; done' 2>&1 | grep -c "Cleanup timeout"
 *
 * Observed with libdatachannel 0.24.1: mode 2 (and 7) reached a cleanup
 * timeout within 7 runs; modes 0 and 4 did not in 40 and 30 runs.
 */
#include <rtc/rtc.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

typedef struct {
	atomic_int gathered, incoming, opened, received, closed;
} peer_t;

static void on_gathering(int pc, rtcGatheringState s, void *p) {
	if (s == RTC_GATHERING_COMPLETE) atomic_store(&((peer_t *)p)->gathered, 1);
}
static void on_state(int pc, rtcState s, void *p) {
	if (s == RTC_CLOSED) atomic_store(&((peer_t *)p)->closed, 1);
}
static void wait_for(atomic_int *flag);
static int MODE;
static void close_pc(int pc, peer_t *p) {
	if (MODE & 1) {
		rtcSetGatheringStateChangeCallback(pc, NULL);
		rtcSetDataChannelCallback(pc, NULL);
	}
	if (MODE & 2) {
		rtcClosePeerConnection(pc);
		wait_for(&p->closed);
	}
	rtcDeletePeerConnection(pc);
}
static void close_dc(int dc) {
	if (MODE & 1) {
		rtcSetOpenCallback(dc, NULL);
		rtcSetMessageCallback(dc, NULL);
	}
	if (MODE & 4) {
		char buf[300000]; int n;
		rtcClose(dc);
		do { n = sizeof buf; } while (rtcReceiveMessage(dc, buf, &n) == 0);
	}
	rtcDeleteDataChannel(dc);
}
static void on_open(int id, void *p) { atomic_store(&((peer_t *)p)->opened, 1); }
static void on_message(int id, const char *m, int n, void *p) { atomic_store(&((peer_t *)p)->received, 1); }
static void on_channel(int pc, int dc, void *p) {
	rtcSetOpenCallback(dc, on_open);
	rtcSetMessageCallback(dc, on_message);
	atomic_store(&((peer_t *)p)->incoming, dc);
}
static void wait_for(atomic_int *flag) {
	for (int i = 0; i < 10000 && !atomic_load(flag); i++) usleep(1000);
	if (!atomic_load(flag)) { fprintf(stderr, "timeout\n"); exit(2); }
}
static int create(peer_t *p) {
	rtcConfiguration c;
	memset(&c, 0, sizeof c);
	c.disableAutoNegotiation = true;
	int pc = rtcCreatePeerConnection(&c);
	rtcSetUserPointer(pc, p);
	rtcSetGatheringStateChangeCallback(pc, on_gathering);
	rtcSetStateChangeCallback(pc, on_state);
	rtcSetDataChannelCallback(pc, on_channel);
	return pc;
}
static void exchange(int from, peer_t *pf, const char *type, int to) {
	static char sdp[65536];
	rtcSetLocalDescription(from, type);
	wait_for(&pf->gathered);
	rtcGetLocalDescription(from, sdp, sizeof sdp);
	rtcSetRemoteDescription(to, sdp, type);
}

int main(int argc, char **argv) {
	int cycles = argc > 1 ? atoi(argv[1]) : 100;
	MODE = argc > 2 ? atoi(argv[2]) : 0;
	rtcInitLogger(RTC_LOG_ERROR, NULL);
	for (int i = 0; i < cycles; i++) {
		peer_t a = {0}, b = {0};
		int pa = create(&a), pb = create(&b);
		int dc = rtcCreateDataChannel(pa, "loopback");
		rtcSetOpenCallback(dc, on_open);
		exchange(pa, &a, "offer", pb);
		exchange(pb, &b, "answer", pa);
		wait_for(&a.opened);
		wait_for(&b.incoming);
		wait_for(&b.opened);
		rtcSendMessage(dc, "cycle", 5);
		wait_for(&b.received);
		close_dc(dc);
		close_dc(atomic_load(&b.incoming));
		close_pc(pb, &b);
		close_pc(pa, &a);
	}
	struct timespec t0, t1;
	clock_gettime(CLOCK_MONOTONIC, &t0);
	rtcCleanup();
	clock_gettime(CLOCK_MONOTONIC, &t1);
	printf("cleanup %.1fs\n", (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9);
	return 0;
}
