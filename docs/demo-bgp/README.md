# OpenShift BGP and NetObserv demo

Run two RHEL 9 VMs on OpenShift Virtualization. One worker's FRR-K8s instance advertises the router VM's launcher Pod IP as a **/32** in **AS 64512** to the RHEL router VM in **AS 64513**. A client VM on the other worker makes HTTPS requests to the router. In NetObserv, look for **destination ASN 64512** on the requests and **source ASN 64512** on the replies. Both VMs, the BGP session, the traffic and Demo Loki live inside the cluster.

NetObserv uses a longest-prefix match against the local ASN and advertised prefixes in the `FRRConfiguration` objects. The /32 limits this demo's ASN label to flow endpoints with the router's launcher Pod IP. The RHEL guest's FRR table demonstrates that the route was actually exchanged. AS 64513 identifies the BGP peer. The HTTPS packets use normal OVN pod routing and the guest keeps its BGP routes out of the forwarding table. [Flowlogs Pipeline ASN extraction](https://github.com/netobserv/flowlogs-pipeline/blob/4be361fc3801/pkg/pipeline/transform/frr/extract.go) · [OpenShift Route Advertisements](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html/advanced_networking/route-advertisements)

## 1. Choose the downstream bundle

The demo was rehearsed on OpenShift 4.22.25 with downstream NetObserv **2.0.1** from the public Red Hat catalog on `stable`. That bundle contains BGP ASN enrichment, Demo Loki and processor RBAC for `FRRConfiguration`. [operators.yaml](operators.yaml) configures this path. Its agent captures secondary networks in privileged mode. Section 6 renders a FlowCollector using the fields accepted by 2.0.1.

The downstream **2.1** build adds the explicit `SecondaryNetworks` flag. During rehearsal, the Konflux bundle was available and its agent, processor and console images could not be pulled from the public Red Hat registry. Use 2.1 when you have a downstream catalog and pull access to the bundle and all its operand images. For a separate catalog, use the [CatalogSource template](downstream-catalog.template.yaml), set the NetObserv Subscription's `spec.source` to `netobserv-demo-downstream`, and update its `name`, `channel` and `startingCSV` for the supplied catalog. Virtualization comes from `redhat-operators` in either case. [Downstream 2.1 CRD](https://raw.githubusercontent.com/openshift/network-observability-operator/496a796679c2db06a45720844f92f4bdaaad9f82/config/crd/bases/flows.netobserv.io_flowcollectors.yaml)

## 2. Prepare the AWS installer input

Merge the [install-config values](install-config.patch.yaml) into your local AWS `install-config.yaml`. Set the domain, AWS region and network CIDRs for your environment. The demo used three `m5.xlarge` control-plane nodes and two `c5n.metal` workers in `us-west-1a` and `us-west-1c`. Allow 160 On-Demand Standard vCPUs for the five cluster nodes and the temporary `m5.xlarge` bootstrap node. Check the quota and budget before launching. [OpenShift Virtualization on AWS](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/observability/virtualization/index) · [AWS instance type offerings](https://docs.aws.amazon.com/cli/latest/reference/ec2/describe-instance-type-offerings.html)

`featureSet: TechPreviewNoUpgrade` enables OVN observability for NetObserv `NetworkEvents`. This feature set prevents minor upgrades and cannot be reverted. The other AWS and cluster settings in the existing template can be reused. [OpenShift Network Events prerequisites](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html-single/network_observability/index) · [OpenShift feature sets](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html/postinstallation_configuration/post-install-cluster-tasks)

The region and instance type can be checked without provisioning:

```bash
aws ec2 describe-instance-type-offerings --region us-west-1 \
  --location-type availability-zone --filters Name=instance-type,Values=c5n.metal \
  --query 'InstanceTypeOfferings[].Location' --output table
```

Use your OpenShift installer workflow with the merged configuration. The example below uses a local `$HOME/cluster.sh` wrapper that reads `$HOME/install-config.yaml` and stores installer output under `$HOME/clusters`. With another workflow, export the kubeconfig from its installer output and start with `oc get clusterversion`.

```bash
cd docs/demo-bgp
DEMO_CLUSTER=netobs-bgp-demo
"$HOME/cluster.sh" create "$DEMO_CLUSTER"
export KUBECONFIG="$HOME/clusters/$DEMO_CLUSTER/auth/kubeconfig"
oc get clusterversion
oc get clusteroperators
oc get nodes -L node.kubernetes.io/instance-type
oc get storageclass
```

Use a new cluster name. Supply a pull secret and SSH public key through your local installer workflow. The cluster needs a working default AWS EBS CSI storage class for Demo Loki and a default virtualization or Kubernetes storage class for the RHEL boot source and VM disk clones.

## 3. Install the downstream operators

If using a supplied downstream index, set `CATALOG_IMAGE` to its digest reference, then render it with `oc process --local -f downstream-catalog.template.yaml -p CATALOG_IMAGE="$CATALOG_IMAGE" | oc apply -n openshift-marketplace -f -`. Confirm the CatalogSource is ready and use a copy of [operators.yaml](operators.yaml) with the NetObserv source and channel adjusted as described above. For the public catalog path:

```bash
oc apply -f operators.yaml
oc get subscription,installplan,csv -n openshift-cnv
oc get subscription,installplan,csv -n openshift-netobserv-operator
```

Inspect each InstallPlan's `spec.clusterServiceVersionNames`. Confirm the NetObserv plan resolves to `network-observability-operator.v2.0.1` for the public catalog or the selected 2.1 CSV for a separate catalog. Approve each matching plan in its namespace with `oc patch installplan <name> -n <namespace> --type=merge -p '{"spec":{"approved":true}}'`. Wait until both installed CSVs report `Succeeded`. Keep manual approval through the rehearsal and demo.

```bash
oc explain flowcollector.spec.processor.bgpEnrichment
oc explain flowcollector.spec.loki.monolithic.installDemoLoki
oc apply -f hyperconverged.yaml
oc wait -n openshift-cnv hyperconverged/kubevirt-hyperconverged \
  --for=condition=Available --timeout=20m
oc get node -l kubevirt.io/schedulable=true
oc get datasource rhel9 -n openshift-virtualization-os-images -o yaml
```

Wait for two KVM-capable workers and the RHEL 9 DataSource to be ready. Install the matching `virtctl` client. The router guest needs access to an entitled RHEL 9 AppStream source for `frr`, `frr-selinux` and `openssl`. Register the router guest through your normal RHEL subscription or Satellite process if the repositories require it. [OpenShift Virtualization installation and boot sources](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/observability/virtualization/index) · [RHEL Application Streams](https://access.redhat.com/support/policy/updates/rhel-app-streams-life-cycle)

## 4. Enable cluster FRR and create the VMs

FRR-K8s is an operand of the built-in Cluster Network Operator. The [network patch](enable-frr.patch.yaml) enables it. The explicit prefix in `FRRConfiguration` scopes this peering to one worker. OVN `RouteAdvertisements` with `PodNetwork` requires selecting all nodes. No MetalLB service advertisement or AWS BGP attachment is needed. [OpenShift FRR-K8s configuration](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html/advanced_networking/route-advertisements)

```bash
oc patch network.operator.openshift.io cluster --type=merge --patch-file enable-frr.patch.yaml
oc get pods -n openshift-frr-k8s -o wide
oc api-resources --api-group=frrk8s.metallb.io
```

Set `SPEAKER_NODE` and `CLIENT_NODE` to two distinct, schedulable bare-metal workers from the node listing. Keep these commands in the same Bash session.

```bash
: "${SPEAKER_NODE:?Set the speaker worker name}"
: "${CLIENT_NODE:?Set the client worker name}"
test "$SPEAKER_NODE" != "$CLIENT_NODE" || { echo 'Select two different workers'; exit 1; }
oc label "node/$SPEAKER_NODE" netobserv-demo=speaker
oc label "node/$CLIENT_NODE" netobserv-demo=client

DEMO_NS=netobserv-bgp-demo
DEMO_SSH_KEY="$HOME/.ssh/id_ed25519"
oc create namespace "$DEMO_NS"
oc process --local -f vms.template.yaml -p "SSH_PUBLIC_KEY=$(cat "$DEMO_SSH_KEY.pub")" |
  oc apply --dry-run=server -n "$DEMO_NS" -f -
oc process --local -f vms.template.yaml -p "SSH_PUBLIC_KEY=$(cat "$DEMO_SSH_KEY.pub")" |
  oc apply -n "$DEMO_NS" -f -
oc apply -f router-service.yaml
for vm in frr-router traffic-client; do
  oc wait -n "$DEMO_NS" --for=create "vmi/$vm" --timeout=5m
  oc wait -n "$DEMO_NS" --for=condition=Ready "vmi/$vm" --timeout=15m
done
oc get vmi,dv,pvc,pod -n "$DEMO_NS" -o wide
```

Both guests use DHCP on the KubeVirt masquerade network. Use the `virt-launcher` Pod IPs for BGP and flow filters. The guest's address reported by `ip addr` is behind KubeVirt NAT. The HTTPS Service is ClusterIP and the BGP listener is reachable on the router pod network. If EBS snapshot cloning is delayed for fresh VM disks, render the manifests with `oc process --local -o json` and use this filter before applying them to import the same RHEL image directly into persistent disks:

```bash
RHEL_IMAGE=$(oc get is rhel9-guest -n openshift-virtualization-os-images -o json |
  jq -er '.status.tags[0].items[0].dockerImageReference')
oc process --local -f vms.template.yaml -p "SSH_PUBLIC_KEY=$(cat "$DEMO_SSH_KEY.pub")" -o json |
  jq --arg image "docker://$RHEL_IMAGE" '
    .items[].spec.dataVolumeTemplates[].spec |=
      (del(.sourceRef) | .source.registry={url:$image,pullMethod:"node"})
  ' | oc apply -n "$DEMO_NS" -f -
```

Use direct import for new disks. A DataVolume's import source cannot be changed in place. [Masquerade mode](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html/virtualization/networking)

## 5. Configure the BGP peer and verify the advertised prefix

```bash
FRR_POD=$(oc get pods -n openshift-frr-k8s --field-selector "spec.nodeName=$SPEAKER_NODE" -o json |
  jq -er '.items[] | select(any(.spec.containers[]; .name=="frr")) | .metadata.name')
SPEAKER_IP=$(oc exec -n openshift-frr-k8s "$FRR_POD" -c frr -- ip -j -4 address show dev ovn-k8s-mp0 |
  jq -er '.[0].addr_info[0].local')
ROUTER_POD_IP=$(oc get pod -n "$DEMO_NS" -l app=frr-router -o json |
  jq -er '[.items[] | select(.metadata.deletionTimestamp == null) | .status.podIP] |
    if length == 1 then .[0] else error("expected one router launcher") end')
CLIENT_POD_IP=$(oc get pod -n "$DEMO_NS" -l app=traffic-client -o json |
  jq -er '[.items[] | select(.metadata.deletionTimestamp == null) | .status.podIP] |
    if length == 1 then .[0] else error("expected one client launcher") end')

virtctl ssh -n "$DEMO_NS" -i "$DEMO_SSH_KEY" demo@vm/frr-router -c 'cloud-init status --wait'
virtctl ssh -n "$DEMO_NS" -i "$DEMO_SSH_KEY" demo@vm/frr-router \
  -c "sudo bash -s -- $SPEAKER_IP $ROUTER_POD_IP" < router-guest.sh

oc process --local -f bgp.template.yaml -p "ROUTER_POD_IP=$ROUTER_POD_IP" \
  -p "SPEAKER_IP=$SPEAKER_IP" |
  oc apply --dry-run=server -n openshift-frr-k8s -f -
oc process --local -f bgp.template.yaml -p "ROUTER_POD_IP=$ROUTER_POD_IP" \
  -p "SPEAKER_IP=$SPEAKER_IP" |
  oc apply -n openshift-frr-k8s -f -

oc get frrconfiguration netobserv-demo-peer -n openshift-frr-k8s -o yaml
virtctl ssh -n "$DEMO_NS" -i "$DEMO_SSH_KEY" demo@vm/frr-router \
  -c 'sudo vtysh -c "show bgp ipv4 unicast summary" -c "show bgp ipv4 unicast"'
```

The [router setup](router-guest.sh) accepts only the router launcher's /32 and exports no guest routes. The [BGP template](bgp.template.yaml) limits the advertisement to the selected worker. Verify that the `FRRConfiguration` lists only `$ROUTER_POD_IP/32` under ASN 64512, and FRR in the RHEL guest has an established session and a route to that same prefix with AS path `64512`.

An unregistered RHEL guest can run the upstream FRRouting container using Podman from the public UBI repositories. This deployment uses FRRouting 10.7.1:

```bash
FRR_IMAGE=quay.io/frrouting/frr@sha256:e995beaa50fdc9edb35eadcfefa29b7f062cc06f2b812613789b68fa541554d2
virtctl ssh -n "$DEMO_NS" -i "$DEMO_SSH_KEY" demo@vm/frr-router \
  -c "sudo env FRR_CONTAINER_IMAGE=$FRR_IMAGE bash -s -- $SPEAKER_IP $ROUTER_POD_IP" < router-guest.sh
```

For this mode, inspect FRR with `sudo podman exec netobserv-demo-frr vtysh`. [FRRouting releases and images](https://frrouting.org/release/)

FRR-K8s initiates TCP/179 from the worker's OVN management address on `ovn-k8s-mp0`. The RHEL guest listens for that peer and appears to FRR-K8s at its launcher Pod IP. If BGP stays in Active or Connect, check the FRR-K8s pod and the guest journal for `netobserv-demo-frr` or `frr`. If the router VMI is recreated, rediscover its Pod IP and update both the guest's receive filter and the peering template before the next run.

## 6. Collect and demonstrate enriched flows

The [FlowCollector](flowcollector.yaml) samples at 1:1, enables all nine capture features from downstream 2.1 in privileged mode, generates flows and conversations, enables availability-zone and BGP enrichment, and deploys the console plugin and built-in Demo Loki. The features include `SecondaryNetworks` for capture across network namespaces. `EbpfManager` changes how programs are loaded. The documented eBPF Manager installation uses a community catalog, so the demo uses the downstream NetObserv agent's native loader. If a downstream eBPF Manager build is available, validate that integration and its feature coverage independently before adding `EbpfManager` to the agent list. [Network Observability eBPF Manager integration](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html-single/network_observability/index) · [eBPF Manager OLM source](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html/networking_operators/ebpf-manager-operator)

```bash
# Public catalog 2.0.1. For downstream 2.1, use flowcollector.yaml directly.
DEMO_FLOWCOLLECTOR=$(mktemp)
oc patch --local -f flowcollector.yaml --type=json -o yaml \
  -p '[{"op":"test","path":"/spec/agent/ebpf/features/6","value":"SecondaryNetworks"},{"op":"remove","path":"/spec/agent/ebpf/features/6"}]' \
  > "$DEMO_FLOWCOLLECTOR"
oc apply --dry-run=server -f "$DEMO_FLOWCOLLECTOR" &&
  oc apply -f "$DEMO_FLOWCOLLECTOR"
rm -f -- "$DEMO_FLOWCOLLECTOR"
oc get flowcollector cluster -o yaml
oc get pods,svc,pvc -n netobserv
oc get pods -n netobserv-privileged
for verb in list watch; do
  oc auth can-i "$verb" frrconfigurations.frrk8s.metallb.io --all-namespaces \
    --as=system:serviceaccount:netobserv:flowlogs-pipeline
done
oc rollout status -n netobserv daemonset/flowlogs-pipeline
oc rollout status -n netobserv deployment/loki
```

Require both RBAC answers to be `yes`. The demo uses the `Direct` deployment model, which supports conversation tracking and runs one processor per node. If using a downstream build with a different processor service account, check the account on the DaemonSet. A `forbidden` error from the FRR informer indicates a bundle permission problem. Keep Loki's 10 GiB demo store private and monitor resource use during rehearsal at sampling 1. Demo Loki is created by NetObserv itself and has no Loki Operator or object store dependency.

```bash
# Direct connection for a clear Pod IP pair and an explicit TLS server name.
virtctl ssh -n "$DEMO_NS" -i "$DEMO_SSH_KEY" demo@vm/traffic-client \
  -c "set -e; for i in {1..10}; do curl -kfsS --max-time 5 \
    --resolve frr-router.netobserv-bgp-demo.svc.cluster.local:8443:$ROUTER_POD_IP \
    https://frr-router.netobserv-bgp-demo.svc.cluster.local:8443/ -o /dev/null; sleep 2; done"

# Service path for DNS and Service NAT fields.
virtctl ssh -n "$DEMO_NS" -i "$DEMO_SSH_KEY" demo@vm/traffic-client \
  -c 'curl -kfsS --max-time 5 https://frr-router.netobserv-bgp-demo.svc.cluster.local/ -o /dev/null'
```

In **Observe → Network Traffic → Traffic flows**, select a time window after the advertisement was applied, clear any quick filters that hide the traffic, and filter on the launcher Pod IPs or port 8443. Add the source and destination ASN columns. Expect `DstASN="64512"` for **client → router**, and `SrcASN="64512"` for **router → client** at host-side observation points. Other addresses in the worker subnet fall outside the /32. Loki preserves the labels on earlier records. For a CLI backup, port-forward `svc/loki` in `netobserv` to `127.0.0.1:3100` and run this Loki instant query over the most recent five minutes. A positive count verifies the label on request flows.

```bash
curl -fsSG http://127.0.0.1:3100/loki/api/v1/query \
  --data-urlencode "query=sum(count_over_time({app=\"netobserv-flowcollector\"} | json | SrcAddr=\"$CLIENT_POD_IP\" | DstAddr=\"$ROUTER_POD_IP\" | DstASN=\"64512\" [5m]))" | jq .
```

Apply [traffic-policy.yaml](traffic-policy.yaml) to produce OVN NetworkEvents. Repeat the allowed HTTPS request from the client, then attempt a connection to the router Pod IP on port 8444 with a short timeout. In the Network Events view, look for an ingress policy drop alongside the allowed traffic. The unsuccessful request alone verifies connectivity behavior. Check the recorded event to prove OVN observability.

## 7. Exercise UDN mapping and IPsec

For UDN mapping, confirm `172.31.240.0/24` is free, apply [udn.yaml](udn.yaml) and wait for its network to be ready, then apply [udn-traffic.yaml](udn-traffic.yaml). Read the IP of `netobserv-bgp-demo/demo-overlay` from the `udn-b` pod's `k8s.v1.cni.cncf.io/network-status` annotation. Run `oc exec -n netobserv-bgp-demo udn-a -- curl -fsS http://<udn-b-ip>:8080/` and check the source and destination network name fields. [OpenShift secondary networks](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html/multiple_networks/secondary-networks)

`IPSec` in the FlowCollector enables tracking. To produce encrypted cross-node traffic, apply the [IPsec network patch](enable-ipsec.patch.yaml) after the BGP rehearsal. First follow the Red Hat MTU migration procedure, allow ESP and UDP 500/4500 internally as documented, and check that MachineConfigPools and cluster operators are healthy. Then run `oc patch network.operator.openshift.io cluster --type=merge --patch-file enable-ipsec.patch.yaml`, wait for the network and machine config rollouts, and repeat the cross-worker HTTPS requests. Check IPsec status for those flows. [OpenShift IPsec enablement and prerequisites](https://docs.redhat.com/en/documentation/openshift_container_platform/4.22/html-single/network_security/index)

## 8. Tear down after the demo

Save any screenshots or query results before teardown. Use your original installer workflow and AWS profile to destroy the cluster. For the local wrapper, run `"$HOME/cluster.sh" delete "$DEMO_CLUSTER"`. The destroy operation removes the cluster and its demo storage.
