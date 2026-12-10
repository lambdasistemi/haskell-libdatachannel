# Isolate every peer, including the Python subprocess. A local host candidate
# on a dummy interface keeps ICE implementations that omit 127/8 interoperable.
set -eu
ip link set lo up
ip link add rtc0 type dummy
ip addr add 192.0.2.1/32 dev rtc0
ip link set rtc0 up
ip route get 192.0.2.1 | grep -q 'dev lo'
exe=$1; shift
exec "$exe" --isolated "$@"
