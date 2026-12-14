#!/usr/bin/env bash
# Run as root inside the disposable RHEL 9 router VM.
set -euo pipefail

speaker_ip=${1:?Pass the FRR-K8s worker OVN management IPv4 address}
router_pod_ip=${2:?Pass the router VM launcher Pod IPv4 address}
python3 - "$speaker_ip" "$router_pod_ip" <<'PY'
from ipaddress import IPv4Address
import sys

IPv4Address(sys.argv[1])
IPv4Address(sys.argv[2])
PY

if [[ -n "${FRR_CONTAINER_IMAGE:-}" ]]; then
    # UBI publishes the container runtime and TLS tooling for unregistered demo guests.
    ubi_repos=https://cdn-ubi.redhat.com/content/public/ubi/dist/ubi9/9/x86_64
    dnf -y --disablerepo='*' \
        --repofrompath="demo-ubi-baseos,$ubi_repos/baseos/os" \
        --repofrompath="demo-ubi-appstream,$ubi_repos/appstream/os" \
        --setopt=demo-ubi-baseos.gpgcheck=1 --setopt=demo-ubi-appstream.gpgcheck=1 \
        --setopt=demo-ubi-baseos.gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-redhat-release \
        --setopt=demo-ubi-appstream.gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-redhat-release \
        install podman openssl
    frr_config=/etc/netobserv-demo/frr.conf
    install -d -m 0755 /etc/netobserv-demo
else
    dnf -y install frr frr-selinux openssl
    sed -i 's/^bgpd=no$/bgpd=yes/' /etc/frr/daemons
    grep -qxF 'bgpd=yes' /etc/frr/daemons
    frr_config=/etc/frr/frr.conf
fi

cat > "$frr_config" <<CONFIG
frr defaults traditional
hostname frr-router
bgp no-rib
ip prefix-list ROUTER-POD-IP seq 10 permit $router_pod_ip/32
route-map FROM-CLUSTER permit 10
 match ip address prefix-list ROUTER-POD-IP
route-map TO-CLUSTER deny 10
router bgp 64513
 bgp router-id 192.0.2.13
 neighbor $speaker_ip remote-as 64512
 neighbor $speaker_ip ebgp-multihop 8
 neighbor $speaker_ip passive
 address-family ipv4 unicast
  neighbor $speaker_ip activate
  neighbor $speaker_ip route-map FROM-CLUSTER in
  neighbor $speaker_ip route-map TO-CLUSTER out
 exit-address-family
CONFIG
if systemctl is-active --quiet firewalld; then
    firewall-cmd --permanent --add-port=179/tcp
    firewall-cmd --permanent --add-port=8443/tcp
    firewall-cmd --reload
fi

if [[ -n "${FRR_CONTAINER_IMAGE:-}" ]]; then
    chmod 0644 "$frr_config"
    podman pull "$FRR_CONTAINER_IMAGE"
    cat > /etc/netobserv-demo/daemons <<'DAEMONS'
zebra=yes
bgpd=yes
vtysh_enable=yes
DAEMONS
    printf '%s\n' 'service integrated-vtysh-config' > /etc/netobserv-demo/vtysh.conf
    cat > /etc/systemd/system/netobserv-demo-frr.service <<UNIT
[Unit]
Description=FRRouting BGP peer for the NetObserv demo
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/bin/podman run --pull=never --rm --replace --name netobserv-demo-frr --network=host --cap-add=NET_ADMIN --cap-add=NET_RAW --cap-add=SYS_ADMIN --volume=$frr_config:/etc/frr/frr.conf:ro,Z --volume=/etc/netobserv-demo/daemons:/etc/frr/daemons:ro,Z --volume=/etc/netobserv-demo/vtysh.conf:/etc/frr/vtysh.conf:ro,Z $FRR_CONTAINER_IMAGE
ExecStop=/usr/bin/podman stop -t 10 netobserv-demo-frr
Restart=on-failure

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
    systemctl enable netobserv-demo-frr.service
    systemctl restart netobserv-demo-frr.service
else
    chown frr:frr "$frr_config"
    chmod 0640 "$frr_config"
    restorecon "$frr_config"
    systemctl enable frr
    systemctl restart frr
fi

install -d -m 0700 -o demo -g demo /var/lib/netobserv-demo
runuser -u demo -- openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 14 \
    -subj /CN=frr-router.netobserv-bgp-demo.svc.cluster.local \
    -keyout /var/lib/netobserv-demo/tls.key -out /var/lib/netobserv-demo/tls.crt
chmod 0600 /var/lib/netobserv-demo/tls.key

cat > /etc/systemd/system/netobserv-demo-https.service <<'UNIT'
[Unit]
Description=NetObserv demo HTTPS endpoint
After=network-online.target

[Service]
User=demo
WorkingDirectory=/var/lib/netobserv-demo
ExecStart=/usr/bin/openssl s_server -www -accept 8443 -cert tls.crt -key tls.key
Restart=on-failure

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable netobserv-demo-https.service
systemctl restart netobserv-demo-https.service
