# Resize a running pod in place

Use this only in an emergency, for example when a pod is throttled on CPU or close to its memory limit and a full deploy would take too long. The normal way to change resources is `global-resources.yaml` and `deploy_<release>`.

Needs kubectl 1.32 or later and a cluster on Kubernetes 1.35 or later.

```bash
kubectl version            # Client Version >= v1.32, Server Version >= v1.35
```

## Before you start

- Keep each request at or below its limit, and keep the same pattern of requests and limits. A resize cannot change the pod's QoS class (`kubectl -n <namespace> get pod <pod> -o jsonpath='{.status.qosClass}'`), and the API rejects a change that would.
- CPU changes do not restart the container. Memory changes restart the container for keycloak and the Node.js services (`resizePolicy` `RestartContainer`), because their heap size is set at start. Check a container's policy with:

  ```bash
  kubectl -n <namespace> get pod <pod> -o jsonpath='{range .spec.containers[*]}{.name}: {.resizePolicy}{"\n"}{end}'
  ```

- For a Deployment managed by an HPA, resize all its replicas together. The HPA compares usage against requests, so replicas with different requests give it a wrong picture.
- On a single node that is full, the resize stays pending and the pod keeps its old size. Check free room with `kubectl describe node`.

## Resize

```bash
kubectl -n <namespace> get pods                       # find the pod
kubectl -n <namespace> patch pod <pod> --subresource resize --patch \
  '{"spec":{"containers":[{"name":"<container>","resources":{"requests":{"cpu":"500m"},"limits":{"cpu":"1"}}}]}}'
```

Change the container name and values. Memory uses the same form (`"memory":"1Gi"`).

## Check

```bash
kubectl -n <namespace> get pod <pod> -o jsonpath='{.status.containerStatuses[*].resources}{"\n"}'
kubectl -n <namespace> get pod <pod> -o jsonpath='{range .status.conditions[*]}{.type} {.status} {.reason} {.message}{"\n"}{end}'
kubectl -n <namespace> get pod <pod> -o jsonpath='{.status.containerStatuses[*].restartCount}{"\n"}'
```

- `status.containerStatuses[].resources` shows the values the container runs with now.
- `PodResizeInProgress` means the node is applying the change.
- `PodResizePending` with reason `Deferred` means the node has no room now; it is retried when room frees up.
- `PodResizePending` with reason `Infeasible` means the node can never fit it. Lower the values or move the work to a larger node.
- With neither condition, the resize is done. The restart count stays the same for a CPU change.

## Make it permanent

A resize lasts only until the pod is recreated: a rollout, a restart, a node reboot, or a new pod from an HPA scale-up. New pods start with the values from the Deployment.

After every resize, make the same change in the instance's `global-resources.yaml` and run `bash deploy_services.sh deploy_<release>`. The deploy rolls the pods once with the new values.

## Undo

Run the same patch with the old values, or recreate the pods with the values from the Deployment: `kubectl -n <namespace> rollout restart deploy/<deployment>`. A `deploy_<release>` with no file change does not recreate the pods.
