#!/usr/bin/env bash
# ITER14 — uji untuk tests/lib/signal_supervisor.py: SIGINT tidak boleh diwarisi sebagai ignored, semua tunggu BERBATAS,
# process group dibersihkan, EXIT trap tetap berjalan. TANPA Docker/MinIO. Seluruh suite berbatas waktu (< ~60 dtk).
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; SUP="${ROOT}/tests/lib/signal_supervisor.py"
W=$(mktemp -d); UNIQ=$((7000 + RANDOM % 900))   # argumen sleep unik, dibangkitkan saat runtime (tidak ada di teks skrip)
trap 'pkill -KILL -f "sleep ${UNIQ}$" 2>/dev/null || true; rm -rf "${W}"' EXIT
fails=0; ok() { echo "  [ok] $1"; }; bad() { echo "  [FAIL] $1"; fails=$((fails+1)); }
field() { sed -nE "s/.* $2=([^ ]+).*/\1/p" <<<"$1"; }       # field <line> <key>
lt()    { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a<b)}'; }     # a < b (float)
now()   { date +%s.%N; }

echo "== G1 KONTROL: metode lama (anak latar di skrip non-interaktif) MENGABAIKAN SIGINT"
t0=$(now); rc=0
bash -c "trap '' INT; sleep 2 & p=\$!; sleep 0.2; kill -INT \$p; wait \$p; echo \$?" > "${W}/ctl" 2>&1 || rc=$?
[[ "$(tail -1 "${W}/ctl")" == 0 ]] && ok "tanpa supervisor: SIGINT diabaikan (anak selesai normal, exit 0) — penyebab uji lama vacuous/menggantung" || bad "kontrol: anak mati oleh SIGINT ($(tail -1 "${W}/ctl"))"

echo "== G2 supervisor MENGEMBALIKAN disposisi default walau launcher mengabaikan SIGINT"
for sig in INT TERM; do
  t0=$(now)
  rc=0; out=$(bash -c "trap '' INT; exec python3 '${SUP}' --signal ${sig} --ready-file /dev/null --timeout 5 -- sleep 30") || rc=$?
  el=$(awk -v a="$(now)" -v b="${t0}" 'BEGIN{printf "%.2f", a-b}')
  expect=$([[ ${sig} == INT ]] && echo 2 || echo 15)
  [[ "$(field "${out}" status)" == "sig:${expect}" && "$(field "${out}" timed_out)" == 0 && "$(field "${out}" group_clean)" == 1 && ${rc} == 0 ]] && lt "${el}" 3 \
    && ok "SIG${sig}: anak mati oleh sinyal (sig:${expect}) dalam ${el}s walau launcher mengabaikan INT" || bad "SIG${sig}: ${out} rc=${rc} elapsed=${el}"
done

echo "== G3 anak KERAS KEPALA (mengabaikan INT/TERM): timeout berbatas, SIGKILL group, exit 124"
t0=$(now); rc=0
out=$(python3 "${SUP}" --signal INT --ready-file "${W}/g3_ready" --ready-timeout 5 --timeout 2 -- bash -c "trap '' INT TERM; touch ${W}/g3_ready; sleep 60") || rc=$?   # siap SETELAH trap terpasang (tanpa race)
el=$(awk -v a="$(now)" -v b="${t0}" 'BEGIN{printf "%.2f", a-b}')
[[ "$(field "${out}" timed_out)" == 1 && "$(field "${out}" group_clean)" == 1 && "$(field "${out}" leftovers_killed)" == 0 && ${rc} == 124 ]] && lt "${el}" 10 \
  && ok "timed_out=1, SIGKILL group (leftovers_killed=0), group_clean=1, exit 124, selesai ${el}s (<10s; tidak menggantung)" || bad "keras kepala: ${out} rc=${rc} elapsed=${el}"

echo "== G4 sisa proses (cucu mengabaikan sinyal) dibersihkan"
out=$(python3 "${SUP}" --signal TERM --ready-file "${W}/gc_ready" --ready-timeout 5 --timeout 5 -- bash -c "(trap '' INT TERM; exec sleep ${UNIQ}) & sleep 0.3; touch ${W}/gc_ready; wait") || true
[[ "$(field "${out}" leftovers_killed)" == 1 && "$(field "${out}" group_clean)" == 1 ]] && ok "cucu 'sleep ${UNIQ}' yang mengabaikan sinyal dibunuh (leftovers_killed=1, group_clean=1)" || bad "leftovers: ${out}"
[[ -z "$(pgrep -f "sleep ${UNIQ}$" || true)" ]] && ok "tidak ada proses yatim tersisa (pgrep kosong)" || { bad "proses yatim tersisa"; pkill -KILL -f "sleep ${UNIQ}$" || true; }

echo "== G5 kondisi tidak siap: berbatas, group bersih"
out=$(python3 "${SUP}" --signal INT --ready-file "${W}/never" --ready-timeout 5 --timeout 3 -- true) || rc=$?
[[ "$(field "${out}" ready)" == 0 && "$(field "${out}" exited_before_ready)" == 1 && ${rc:-0} == 2 ]] && ok "anak selesai sebelum siap => ready=0, exit 2" || bad "tidak siap (exit dini): ${out}"
t0=$(now); rc=0; out=$(python3 "${SUP}" --signal INT --ready-file "${W}/never" --ready-timeout 1 --timeout 3 -- sleep 30) || rc=$?
el=$(awk -v a="$(now)" -v b="${t0}" 'BEGIN{printf "%.2f", a-b}')
[[ "$(field "${out}" ready)" == 0 && "$(field "${out}" group_clean)" == 1 && ${rc} == 2 ]] && lt "${el}" 6 && ok "siap tak pernah tercapai => dibunuh, ${el}s (<6s)" || bad "ready-timeout: ${out} rc=${rc} el=${el}"

echo "== G6 kesiapan via direktori non-kosong + EXIT trap tetap berjalan"
mkdir "${W}/rd"
out=$(python3 "${SUP}" --signal TERM --ready-dir "${W}/rd" --ready-timeout 5 --timeout 5 -- bash -c "trap 'echo cleaned > ${W}/cleaned' EXIT; touch ${W}/rd/x; sleep 30") || true
st="$(field "${out}" status)"
{ [[ "${st}" == "exit:143" || "${st}" == "sig:15" ]] && [[ -f "${W}/cleaned" ]]; } && ok "SIGTERM: EXIT trap berjalan (berkas cleaned ada), status=${st}" || bad "EXIT trap: ${out} cleaned=$([[ -f ${W}/cleaned ]] && echo ya || echo tidak)"
rm -f "${W}/cleaned"; rm -f "${W}/rd/x"
out=$(python3 "${SUP}" --signal INT --ready-dir "${W}/rd" --ready-timeout 5 --timeout 5 -- bash -c "trap 'echo cleaned > ${W}/cleaned' EXIT; touch ${W}/rd/x; sleep 30") || true
st="$(field "${out}" status)"
{ [[ "${st}" == "exit:130" || "${st}" == "sig:2" ]] && [[ -f "${W}/cleaned" ]]; } && ok "SIGINT: EXIT trap berjalan (berkas cleaned ada), status=${st}" || bad "EXIT trap INT: ${out}"

if [[ "${fails}" -ne 0 ]]; then echo "=== ${fails} PEMERIKSAAN SIGNAL SUPERVISOR GAGAL ==="; exit 1; fi
echo "=== SELURUH UJI SIGNAL SUPERVISOR LULUS ==="
