#!/usr/bin/env bash
# Stub `docker` & `mc` untuk uji unit (TANPA Docker/MinIO nyata). Di-source oleh tests/test_smoke_minio_rotation.sh dan
# tests/test_minio_verify_classification.sh. Output error mc bersifat SINTETIS (bentuk JSON diasumsikan dari perilaku mc
# yang diketahui; BELUM diverifikasi terhadap mc RELEASE.2024-10-02T08-27-28Z — lihat docs/PHASE2_ITER13_REMEDIATION.md).
#
# Env kontrol stub: STUB_BIN STUB_STATE STUB_LOG STUB_ORIG_PWD ROT_EXPECT_B
#   STUB_FAIL_RESTORE/STUB_FAIL_RC, STUB_VERIFY_RC, STUB_SLEEP_VERIFY (tidur sekali pada verifikasi pertama), STUB_STALE_ACCEPTS, STUB_ACCEPT_ALL, STUB_SLEEP, STUB_ARGV_LOG
#   STUB_MC_REJECT_MODE / STUB_MC_ACCEPT_MODE: "<kind>" (gagal pada alias set) atau "ls:<kind>" (gagal pada ls)
#   kind: auth invalidkey conn_refused dns timeout tls endpoint nosuchbucket accessdenied unknown mixed authnojson empty
install_minio_stubs() {
  local dir="$1"; mkdir -p "${dir}"
  cat > "${dir}/docker" <<'STUB'
#!/usr/bin/env bash
[[ -n "${STUB_ARGV_LOG:-}" ]] && printf '%s\n' "$*" >> "${STUB_ARGV_LOG}"     # argv MENTAH (hanya untuk uji dengan canary)
printf '%s\n' "$*" | sed -E 's/PGPASSWORD=[^ ]*/PGPASSWORD=<v>/' >> "${STUB_LOG}"
[[ -n "${STUB_SLEEP:-}" ]] && sleep "${STUB_SLEEP}"
[[ "${1:-}" == "compose" && "${2:-}" == "run" ]] || exit 0
shift 2
mounts=(); entry=""; script=""; args=("$@"); i=0
while [[ $i -lt ${#args[@]} ]]; do
  case "${args[$i]}" in
    -v) mounts+=("${args[$((i+1))]}"); i=$((i+2)) ;;
    -e) i=$((i+2)) ;;
    --entrypoint) entry="${args[$((i+1))]}"; i=$((i+2)) ;;
    -c) script="${args[$((i+1))]}"; i=$((i+2)) ;;
    *) i=$((i+1)) ;;
  esac
done
if [[ -z "${entry}" ]]; then                      # minio-init biasa
  if [[ "${MINIO_BATCH_READER_PASSWORD:-}" != "${STUB_ORIG_PWD:-}" ]]; then   # override lewat ENVIRONMENT proses
    echo "ENV_OVERRIDE=yes" >> "${STUB_LOG}.env"; echo B > "${STUB_STATE}"; exit 0
  fi
  echo "RESTORE" >> "${STUB_LOG}.restore"
  [[ "${STUB_FAIL_RESTORE:-0}" == "1" ]] && { echo "mc: <ERROR> boom secret=${MINIO_BATCH_READER_PASSWORD:-}" >&2; exit "${STUB_FAIL_RC:-23}"; }
  echo A > "${STUB_STATE}"; exit 0
fi
if [[ -n "${STUB_SLEEP_VERIFY:-}" && ! -e "${STUB_STATE}.slept" ]]; then : > "${STUB_STATE}.slept"; sleep "${STUB_SLEEP_VERIFY}"; fi   # ITER14: tidur HANYA pada verifikasi pertama
if [[ -n "${STUB_VERIFY_RC:-}" ]]; then echo "verify gagal paksa pw=${MINIO_BATCH_READER_PASSWORD:-}" >&2; exit "${STUB_VERIFY_RC}"; fi
for m in "${mounts[@]:-}"; do                     # petakan mount -v host:cont[:ro] ke path host; catat izin (tanpa isi)
  [[ -n "${m}" ]] || continue
  src="${m%%:*}"; rest="${m#*:}"; dst="${rest%%:*}"
  stat -c 'dir=%a' "${src}" >> "${STUB_LOG}.perms"; for f in "${src}"/*; do stat -c 'file=%a' "$f" >> "${STUB_LOG}.perms"; done
  script="${script//${dst}/${src}}"
done
env PATH="${STUB_BIN}:${PATH}" sh -c "${script}"
STUB
  cat > "${dir}/mc" <<'STUB'
#!/bin/sh
[ "$1" = "--json" ] && shift
D="${STUB_STATE}.alias"
emit() { case "$1" in
  auth)         printf '%s\n' '{"status":"error","error":{"message":"Unable to list","cause":{"message":"The request signature we calculated does not match the signature you provided. Check your key and signing method.","error":{"Code":"SignatureDoesNotMatch","Message":"The request signature we calculated does not match the signature you provided."}},"type":"error"}}' ;;
  invalidkey)   printf '%s\n' '{"status":"error","error":{"message":"Unable to list","cause":{"message":"The Access Key Id you provided does not exist in our records.","error":{"Code":"InvalidAccessKeyId"}},"type":"error"}}' ;;
  conn_refused) printf '%s\n' '{"status":"error","error":{"message":"Unable to list","cause":{"message":"Get \"http://minio:9000/bronze/?location=\": dial tcp 172.18.0.5:9000: connect: connection refused","error":{}},"type":"error"}}' ;;
  dns)          printf '%s\n' '{"status":"error","error":{"message":"Unable to list","cause":{"message":"Get \"http://minio:9000/\": dial tcp: lookup minio on 127.0.0.11:53: no such host","error":{}},"type":"error"}}' ;;
  timeout)      printf '%s\n' '{"status":"error","error":{"message":"Unable to list","cause":{"message":"context deadline exceeded (Client.Timeout exceeded while awaiting headers)","error":{}},"type":"error"}}' ;;
  tls)          printf '%s\n' '{"status":"error","error":{"message":"Unable to list","cause":{"message":"tls: failed to verify certificate: x509: certificate signed by unknown authority","error":{}},"type":"error"}}' ;;
  endpoint)     printf '%s\n' '{"status":"error","error":{"message":"Unable to list","cause":{"message":"Server not ready","error":{"Code":"ServiceUnavailable"}},"type":"error"}}' ;;
  nosuchbucket) printf '%s\n' '{"status":"error","error":{"message":"Unable to list","cause":{"message":"The specified bucket does not exist","error":{"Code":"NoSuchBucket"}},"type":"error"}}' ;;
  accessdenied) printf '%s\n' '{"status":"error","error":{"message":"Unable to list","cause":{"message":"Access Denied.","error":{"Code":"AccessDenied"}},"type":"error"}}' ;;
  unknown)      printf '%s\n' '{"status":"error","error":{"message":"something unexpected happened"}}' ;;
  mixed)        printf '%s\n' '{"status":"error","error":{"message":"Unable to list","cause":{"message":"dial tcp 172.18.0.5:9000: i/o timeout","error":{"Code":"SignatureDoesNotMatch"}},"type":"error"}}' ;;
  authnojson)   printf '%s\n' 'mc: <ERROR> Unable to list. SignatureDoesNotMatch' ;;
  empty)        : ;;
esac; }
mode_for() { case "$1" in v_reject) echo "${STUB_MC_REJECT_MODE:-}";; v_accept) echo "${STUB_MC_ACCEPT_MODE:-}";; esac; }
case "$1 $2" in
  "alias set")
    m=$(mode_for "$3")
    if [ -n "$m" ] && [ "${m#ls:}" = "$m" ]; then emit "$m"; exit 1; fi
    echo "$6" > "${D}.$3"; exit 0 ;;
  "alias remove") rm -f "${D}.$3"; exit 0 ;;
esac
if [ "$1" = ls ]; then
  name="${2%%/*}"; m=$(mode_for "$name")
  if [ -n "$m" ] && [ "${m#ls:}" != "$m" ]; then emit "${m#ls:}"; exit 1; fi
  pw=$(cat "${D}.${name}" 2>/dev/null || echo); cur=$(cat "${STUB_STATE}")
  [ "${STUB_STALE_ACCEPTS:-0}" = 1 ] && [ "${cur}" = A ] && exit 0
  [ "${STUB_ACCEPT_ALL:-0}" = 1 ] && exit 0
  if [ "${cur}" = A ] && [ "${pw}" = "${STUB_ORIG_PWD}" ]; then exit 0; fi
  if [ "${cur}" = B ] && [ "${pw}" = "${ROT_EXPECT_B}" ]; then exit 0; fi
  emit auth; exit 1
fi
exit 0
STUB
  chmod +x "${dir}/docker" "${dir}/mc"
}
