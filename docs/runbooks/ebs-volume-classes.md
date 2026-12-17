# Change EBS disk speed with VolumeAttributesClass

A VolumeAttributesClass sets the IOPS and throughput of an EBS volume. A PVC can move from one class to another while its pod keeps running. `provision_infra.sh aws default_sc` creates two classes:

| Class | Type | IOPS | Throughput |
| --- | --- | --- | --- |
| `gp3-standard` | gp3 | 3000 | 125 MiB/s |
| `gp3-fast` | gp3 | 6000 | 250 MiB/s |

`gp3-standard` matches the gp3 baseline, so it costs nothing extra. No PVC uses a class until you patch it.

## Before you start

1. Check the EBS CSI add-on version. It must be v1.51.1 or later. Versions v1.50.0 to v1.51.0 have a throughput bug.

   ```bash
   aws eks describe-addon --cluster-name <name>-<environment>-cluster --addon-name aws-ebs-csi-driver \
     --region <region> --query addon.addonVersion --output text
   ```

   If `aws.ebs_csi_addon_version` is set in `infra.yaml`, it must not pin an older version.

2. Check that the `csi-resizer` sidecar of the controller handles volume attributes. Print its image and arguments:

   ```bash
   kubectl -n kube-system get deploy ebs-csi-controller \
     -o jsonpath='{range .spec.template.spec.containers[?(@.name=="csi-resizer")]}{.image}{"\n"}{.args}{"\n"}{end}'
   ```

   The arguments must not contain `VolumeAttributesClass=false`. If a test move on a dev volume does not complete, check the `csi-resizer` version against the EBS CSI driver release notes before using the classes on other instances.

3. Check that the classes exist:

   ```bash
   kubectl get volumeattributesclass
   ```

   If they are missing, run `bash provision_infra.sh aws default_sc`.

## Move a PVC to another class

```bash
kubectl -n <namespace> get pvc                       # find the PVC name
kubectl -n <namespace> patch pvc <pvc> -p '{"spec":{"volumeAttributesClassName":"gp3-fast"}}'
```

The pod keeps running and the restart count does not change.

## Check the change

```bash
kubectl -n <namespace> get pvc <pvc> -o jsonpath='{.status.currentVolumeAttributesClassName}{"\n"}'
kubectl -n <namespace> get pvc <pvc> -o jsonpath='{.status.modifyVolumeStatus}{"\n"}'
```

The first command prints the new class name once the change is done. While it runs, the second shows `InProgress`; it is empty when no change is waiting.

Check the EBS volume itself:

```bash
vol=$(kubectl get pv "$(kubectl -n <namespace> get pvc <pvc> -o jsonpath='{.spec.volumeName}')" \
  -o jsonpath='{.spec.csi.volumeHandle}')
aws ec2 describe-volumes --volume-ids "$vol" --region <region> \
  --query 'Volumes[0].{Iops:Iops,Throughput:Throughput}'
```

## Roll back

Patch the PVC back to `gp3-standard`:

```bash
kubectl -n <namespace> patch pvc <pvc> -p '{"spec":{"volumeAttributesClassName":"gp3-standard"}}'
```

## Limits

- EBS allows one change per volume every 6 hours. A request inside that window waits and is applied when the window ends; it does not fail. Plan the move and the rollback with this in mind.
- Extra IOPS and throughput above the gp3 baseline are billed for as long as they are set.
- A class's parameters cannot be edited. A new setting needs a new class with a new name, added to `infra/aws/scripts/gp3-vac.yaml`.
- Do not add `volumeAttributesClassName` to a StatefulSet's `volumeClaimTemplates` (Postgres, Redis, Loki, Prometheus). That field cannot change on an existing StatefulSet, so `helm upgrade` fails. Patch the PVC directly.
