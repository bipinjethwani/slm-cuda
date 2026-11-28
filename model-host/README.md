# model-host

The GPU host's deployment unit: the vLLM model server, the nginx gateway in front of it, and the host
and GPU exporters. One Podman Compose project, `taco-model`, managed independently of everything on
the desktop. Used from module 1 onward; exporters from module 4.

```
model-host/
  compose.yaml              project taco-model: vllm (GPU via CDI), gateway (nginx), node-exporter,
                            dcgm-exporter, nvidia-smi-exporter (fallback)
  env.sh                    host settings, pinned image tag and model revisions, the taco-slm alias, COMPOSE_FILE,
                            the three candidate definitions, and the `tools` shell function
  serve.sh                  build VLLM_ARGS for a candidate (served as taco-slm plus its own name) and
                            `podman compose up -d --force-recreate vllm`
  release.sh                module 5: apply, roll back, and show releases from releases/*.json (needs jq)
  releases/                 module 5: release manifests (r1-qwen3-14b baseline, r2-llama-3.1-8b candidate)
  gateway/nginx.conf        reverse proxy on :8080 -> fixed vllm upstream address; keeps the caller's
                            X-Request-ID, JSON access log (module 6 adds TLS and keys)
  exporters/dcgm-counters.csv   the GPU fields a GeForce card reports
  sample_vram.sh            host-side nvidia-smi sampler; feeds the screen tool's --vram-log
```