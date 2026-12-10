/*
 * Fill rtcConfiguration on the C side so the Haskell binding does not depend
 * on the structure layout. Every field not set here is zero: default
 * certificate, all transport policies, automatic ports, MTU and message size.
 * Negotiation is explicit: the application calls rtcSetLocalDescription.
 */
#include <string.h>
#include <rtc/rtc.h>

int hs_rtc_create_peer_connection(const char **ice_servers, int ice_server_count) {
	rtcConfiguration config;
	memset(&config, 0, sizeof config);
	config.iceServers = ice_servers;
	config.iceServersCount = ice_server_count;
	config.disableAutoNegotiation = true;
	return rtcCreatePeerConnection(&config);
}
