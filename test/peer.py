"""An aiortc peer. Exchange SDP through lines terminated by a single dot."""
import asyncio
import sys
from aiortc import RTCConfiguration, RTCPeerConnection, RTCSessionDescription


async def read_sdp(kind):
    lines = []
    while True:
        line = await asyncio.to_thread(sys.stdin.readline)
        if not line:
            raise EOFError("incomplete SDP")
        if line.strip() == ".":
            break
        lines.append(line.rstrip("\r\n"))
    return RTCSessionDescription(sdp="\r\n".join(lines) + "\r\n", type=kind)


def write_sdp(description):
    print(description.sdp.rstrip(), ".", sep="\n", flush=True)


async def main(role):
    peer = RTCPeerConnection(RTCConfiguration(iceServers=[]))
    delivered = asyncio.Event()

    def attach(channel):
        assert channel.label == "interop" and channel.ordered
        assert channel.maxRetransmits is None and channel.maxPacketLifeTime is None

        @channel.on("message")
        def receive(payload):
            if payload == b"hs\x00peer":
                channel.send(b"py\x00peer")
            elif payload == b"received":
                delivered.set()
            else:
                raise ValueError(f"unexpected message: {payload!r}")

    try:
        if role == "offer":
            attach(peer.createDataChannel("interop"))
            await peer.setLocalDescription(await peer.createOffer())
            write_sdp(peer.localDescription)
            await peer.setRemoteDescription(await read_sdp("answer"))
        else:
            peer.on("datachannel", attach)
            await peer.setRemoteDescription(await read_sdp("offer"))
            await peer.setLocalDescription(await peer.createAnswer())
            write_sdp(peer.localDescription)
        await asyncio.wait_for(delivered.wait(), 20)
        print("received", flush=True)
    finally:
        await peer.close()


if __name__ == "__main__":
    asyncio.run(main(sys.argv[1]))
