#!/usr/bin/env bash
# ISSUE-P1-01 (ITER12) — Klasifikasi hasil `gpg --verify` berbasis --status-file, diproses PER BLOK `NEWSIG`.
# Di-source oleh scripts/prepare_offline_artifacts.sh dan tests/test_gpg_*.sh. TIDAK mengubah opsi shell pemanggil
# (tidak ada `set +e` / `set -e`).
#
# KEBIJAKAN (fail closed; seluruh poin diuji di tests/test_gpg_status_classification.sh & tests/test_gpg_iter12_regressions.sh):
#  1. Exit code gpg dipakai sebagai gerbang: kelas sukses (PASS_PINNED/GOODSIG_UNPINNED) HANYA bila gpg_rc==0 dan tidak ada
#     token FAILURE; SKIPPED_NO_PUBKEY HANYA bila gpg_rc==2 (kode gpg untuk kunci hilang). Selain itu => FAIL_GPG_EXIT.
#  2. Status dikelompokkan per `NEWSIG`. Satu blok = satu signature. GOODSIG harus berpasangan dengan VALIDSIG pada blok
#     yang sama dan key ID GOODSIG harus = 16 hex terakhir fingerprint signing-key (VALIDSIG field-1). ERRSIG(reason 9)
#     harus berpasangan dengan NO_PUBKEY ber-key-ID SAMA pada blok yang sama. Duplikat/ambigu => fatal.
#  3. Token status yang tidak dikenal (tidak ada di allowlist informasional atau daftar fatal) => FAIL_UNKNOWN_STATUS,
#     walaupun ada signature valid.
#  4. Kebijakan multi-signature (hasil TIDAK bergantung urutan):
#       - ada signature BADSIG/kedaluwarsa/ERRSIG-lain/ambigu           => fatal
#       - campuran signature valid + signature kunci-hilang             => FAIL_MULTISIG_PARTIAL (fatal)
#       - semua kunci-hilang                                            => SKIPPED_NO_PUBKEY (manual review)
#       - semua valid: PASS_PINNED hanya bila SETIAP signature dipin; bila ada yang belum dipin => GOODSIG_UNPINNED
#  5. Semantik pin: fingerprint PRIMARY key penerbit (field terakhir VALIDSIG). Fingerprint signing-subkey dicatat
#     sebagai bukti audit tetapi TIDAK dicocokkan dengan pin (pin berisi fingerprint subkey => GOODSIG_UNPINNED).
#
# Output (variabel global; untuk >1 signature berupa daftar terurut dipisah koma):
#   GPG_CLASS, GPG_DETAIL, GPG_KEYID, GPG_SIGNER_FPR (primary), GPG_SIGNING_FPR (signing key), GPG_SIG_COUNT
# Return: 0 = non-fatal (PASS_PINNED / GOODSIG_UNPINNED / SKIPPED_NO_PUBKEY), 1 = fatal (FAIL_*)

GPG_CLASS=""; GPG_DETAIL=""; GPG_KEYID=""; GPG_SIGNER_FPR=""; GPG_SIGNING_FPR=""; GPG_SIG_COUNT=0
_GPG_VERIFY_TMPDIRS=()

# Token informasional yang dikeluarkan gpg 2.4.x pada verifikasi normal (diamati pada gpg nyata) + padanan terdokumentasi.
_GPG_BENIGN_TOKENS=" NEWSIG KEY_CONSIDERED SIG_ID FAILURE PLAINTEXT PLAINTEXT_LENGTH VERIFICATION_COMPLIANCE_MODE NOTATION_NAME NOTATION_DATA POLICY_URL TRUST_UNDEFINED TRUST_NEVER TRUST_MARGINAL TRUST_FULLY TRUST_ULTIMATE "
_GPG_EXPIRED_TOKENS=" EXPSIG EXPKEYSIG REVKEYSIG KEYEXPIRED SIGEXPIRED KEYREVOKED "
_GPG_ERROR_TOKENS=" ERROR UNEXPECTED INV_SGNR NO_SGNR "
_GPG_BLOCK_TOKENS=" GOODSIG VALIDSIG ERRSIG NO_PUBKEY BADSIG "

_gpg_is_fpr() { [[ "$1" =~ ^([0-9A-Fa-f]{40}|[0-9A-Fa-f]{64})$ ]]; }
_gpg_upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }
_gpg_fail() { GPG_CLASS="$1"; GPG_DETAIL="$2"; return 1; }
_gpg_join_sorted() { printf '%s\n' "$@" | sort -u | paste -sd, -; }

# gpg_fingerprint_is_pinned <filename> <fingerprint> <pinfile>
# Format baris pin: <FINGERPRINT 40/64 hex>  <filename>   (komentar '#' diabaikan)
gpg_fingerprint_is_pinned() {
  local fname="$1" fpr="$2" pinfile="$3"
  [[ -n "${fpr}" && -f "${pinfile}" ]] || return 1
  fpr=$(_gpg_upper "$(printf '%s' "${fpr}" | tr -d '[:space:]')")
  awk -v f="${fname}" -v p="${fpr}" '
    /^[[:space:]]*#/ || NF < 2 { next }
    { fp=toupper($1); if (fp ~ /^[0-9A-F]+$/ && (length(fp)==40 || length(fp)==64) && $2==f && fp==p) found=1 }
    END { exit(found ? 0 : 1) }' "${pinfile}"
}

# classify_gpg_status <status_file> <gpg_rc> <filename> <pinfile>
classify_gpg_status() {
  local status_file="$1" gpg_rc="$2" fname="$3" pinfile="${4:-}"
  GPG_CLASS="FAIL_UNCLASSIFIED"; GPG_DETAIL=""; GPG_KEYID=""; GPG_SIGNER_FPR=""; GPG_SIGNING_FPR=""; GPG_SIG_COUNT=0

  if [[ ! -s "${status_file}" ]]; then
    _gpg_fail FAIL_UNCLASSIFIED "gpg tidak menghasilkan status (rc=${gpg_rc})"; return 1
  fi

  local -A b_good b_goodkey b_valid b_sigfpr b_primary b_vtoks b_bad b_err b_errkey b_errrc b_errfpr b_nopub b_nopubkey
  local nblocks=0 cur=0 line tok_name
  local has_bad="" has_exp="" has_armor=0 has_nodata="" has_failure=0 err_tok="" unknown_tok="" nodata_code="" ambiguity=""
  local -a tok

  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ -n "${line// }" ]] || continue
    if [[ "${line}" != "[GNUPG:] "* ]]; then unknown_tok="<baris non-status>"; continue; fi
    read -r -a tok <<< "${line}"
    tok_name="${tok[1]:-}"
    case "${tok_name}" in
      NEWSIG) nblocks=$((nblocks+1)); cur=${nblocks} ;;
      GOODSIG|VALIDSIG|ERRSIG|NO_PUBKEY|BADSIG)
        if [[ "${cur}" -eq 0 ]]; then ambiguity="${tok_name} tanpa NEWSIG"; fi
        case "${tok_name}" in
          GOODSIG)   [[ -z "${b_good[$cur]:-}" ]] || ambiguity="GOODSIG ganda pada satu signature"; b_good[$cur]=1; b_goodkey[$cur]="${tok[2]:-}" ;;
          VALIDSIG)  [[ -z "${b_valid[$cur]:-}" ]] || ambiguity="VALIDSIG ganda pada satu signature"; b_valid[$cur]=1
                     b_sigfpr[$cur]="${tok[2]:-}"; b_vtoks[$cur]="${#tok[@]}"
                     if [[ "${#tok[@]}" -ge 12 ]]; then b_primary[$cur]="${tok[$((${#tok[@]}-1))]}"; fi ;;
          ERRSIG)    [[ -z "${b_err[$cur]:-}" ]] || ambiguity="ERRSIG ganda pada satu signature"; b_err[$cur]=1
                     b_errkey[$cur]="${tok[2]:-}"; b_errrc[$cur]="${tok[7]:-}"; b_errfpr[$cur]="${tok[8]:-}" ;;
          NO_PUBKEY) [[ -z "${b_nopub[$cur]:-}" ]] || ambiguity="NO_PUBKEY ganda pada satu signature"; b_nopub[$cur]=1; b_nopubkey[$cur]="${tok[2]:-}" ;;
          BADSIG)    has_bad="${tok[2]:-?}"; b_bad[$cur]=1 ;;
        esac ;;
      BADARMOR) has_armor=1 ;;
      NODATA)   has_nodata=1; nodata_code="${tok[2]:-}" ;;
      FAILURE)  has_failure=1 ;;
      *)
        if [[ "${_GPG_EXPIRED_TOKENS}" == *" ${tok_name} "* ]]; then has_exp="${tok_name} ${tok[2]:-}"
        elif [[ "${_GPG_ERROR_TOKENS}" == *" ${tok_name} "* ]]; then err_tok="${tok_name}"
        elif [[ "${_GPG_BENIGN_TOKENS}" == *" ${tok_name} "* ]]; then :
        else unknown_tok="${tok_name:-<kosong>}"; fi ;;
    esac
  done < "${status_file}"

  # --- fatal global (urutan prioritas; tidak bergantung pada NEWSIG) ---
  [[ -z "${has_bad}" ]]   || { _gpg_fail FAIL_BADSIG "signature tidak cocok dengan artefak (BADSIG key=${has_bad})"; return 1; }
  [[ -z "${has_exp}" ]]   || { _gpg_fail FAIL_EXPIRED_OR_REVOKED "signature/kunci kedaluwarsa atau dicabut (${has_exp})"; return 1; }
  [[ "${has_armor}" -eq 0 ]] || { _gpg_fail FAIL_MALFORMED "armor signature rusak (BADARMOR)"; return 1; }
  [[ -z "${has_nodata}" ]] || { _gpg_fail FAIL_NODATA "tidak ada data signature yang valid (NODATA ${nodata_code})"; return 1; }
  [[ -z "${err_tok}" ]]   || { _gpg_fail FAIL_GPG_STATUS_ERROR "gpg melaporkan status error (${err_tok})"; return 1; }
  [[ -z "${unknown_tok}" ]] || { _gpg_fail FAIL_UNKNOWN_STATUS "token status tidak dikenal '${unknown_tok}' (fail-closed; tinjau manual lalu tambahkan ke allowlist bila memang informasional)"; return 1; }
  [[ -z "${ambiguity}" ]] || { _gpg_fail FAIL_UNCLASSIFIED "status ambigu: ${ambiguity}"; return 1; }
  [[ "${nblocks}" -gt 0 ]] || { _gpg_fail FAIL_UNCLASSIFIED "tidak ada blok NEWSIG (tidak ada signature yang dapat dinilai)"; return 1; }

  # --- evaluasi per blok signature ---
  local i n_good=0 n_missing=0 n_unpinned=0
  local -a keyids=() primaries=() signings=() missing_keys=()
  local gk sf pf ek
  for ((i=1; i<=nblocks; i++)); do
    if [[ -n "${b_err[$i]:-}" ]]; then
      ek=$(_gpg_upper "${b_errkey[$i]}")
      if [[ "${b_errrc[$i]}" != "9" ]]; then
        _gpg_fail FAIL_ERRSIG "signature #${i}: gagal diperiksa bukan karena kunci hilang (ERRSIG key=${ek} reason=${b_errrc[$i]})"; return 1
      fi
      if [[ -z "${b_nopub[$i]:-}" ]]; then
        _gpg_fail FAIL_ERRSIG "signature #${i}: ERRSIG reason 9 tanpa NO_PUBKEY pada signature yang sama (key=${ek})"; return 1
      fi
      if [[ "$(_gpg_upper "${b_nopubkey[$i]}")" != "${ek}" ]]; then
        _gpg_fail FAIL_ERRSIG "signature #${i}: key ID NO_PUBKEY (${b_nopubkey[$i]}) tidak sama dengan ERRSIG (${ek})"; return 1
      fi
      if _gpg_is_fpr "${b_errfpr[$i]:-}" && [[ "$(_gpg_upper "${b_errfpr[$i]}")" != *"${ek}" ]]; then
        _gpg_fail FAIL_ERRSIG "signature #${i}: fingerprint ERRSIG tidak sesuai key ID (${ek})"; return 1
      fi
      if [[ -n "${b_good[$i]:-}" || -n "${b_valid[$i]:-}" ]]; then
        _gpg_fail FAIL_UNCLASSIFIED "signature #${i}: ERRSIG bercampur GOODSIG/VALIDSIG pada blok yang sama"; return 1
      fi
      n_missing=$((n_missing+1)); missing_keys+=("${ek}"); keyids+=("${ek}")
    elif [[ -n "${b_nopub[$i]:-}" ]]; then
      _gpg_fail FAIL_UNCLASSIFIED "signature #${i}: NO_PUBKEY tanpa ERRSIG pada signature yang sama"; return 1
    elif [[ -n "${b_good[$i]:-}" && -n "${b_valid[$i]:-}" ]]; then
      gk=$(_gpg_upper "${b_goodkey[$i]}"); sf=$(_gpg_upper "${b_sigfpr[$i]}"); pf=$(_gpg_upper "${b_primary[$i]:-}")
      if ! _gpg_is_fpr "${sf}"; then _gpg_fail FAIL_UNCLASSIFIED "signature #${i}: fingerprint signing-key pada VALIDSIG tidak valid"; return 1; fi
      if ! _gpg_is_fpr "${pf}"; then _gpg_fail FAIL_UNCLASSIFIED "signature #${i}: VALIDSIG tanpa fingerprint primary-key (token=${b_vtoks[$i]:-0}); identitas pin tidak dapat ditentukan"; return 1; fi
      if [[ "${sf}" != *"${gk}" || -z "${gk}" ]]; then
        _gpg_fail FAIL_UNCLASSIFIED "signature #${i}: key ID GOODSIG (${gk}) tidak cocok dengan fingerprint signing-key VALIDSIG"; return 1
      fi
      n_good=$((n_good+1)); keyids+=("${gk}"); primaries+=("${pf}"); signings+=("${sf}")
      gpg_fingerprint_is_pinned "${fname}" "${pf}" "${pinfile}" || n_unpinned=$((n_unpinned+1))
    elif [[ -n "${b_good[$i]:-}" || -n "${b_valid[$i]:-}" ]]; then
      _gpg_fail FAIL_UNCLASSIFIED "signature #${i}: GOODSIG dan VALIDSIG harus berpasangan pada blok yang sama"; return 1
    else
      _gpg_fail FAIL_UNCLASSIFIED "signature #${i}: blok NEWSIG tanpa status hasil"; return 1
    fi
  done

  GPG_SIG_COUNT="${nblocks}"
  GPG_KEYID=$(_gpg_join_sorted "${keyids[@]}")
  if [[ "${n_good}" -gt 0 ]]; then GPG_SIGNER_FPR=$(_gpg_join_sorted "${primaries[@]}"); GPG_SIGNING_FPR=$(_gpg_join_sorted "${signings[@]}"); fi

  if [[ "${n_good}" -gt 0 && "${n_missing}" -gt 0 ]]; then
    _gpg_fail FAIL_MULTISIG_PARTIAL "kebijakan multi-signature: ${n_good} signature valid tetapi ${n_missing} signature kuncinya hilang (${GPG_KEYID}); ditolak"; return 1
  fi
  if [[ "${n_missing}" -gt 0 ]]; then
    if [[ "${gpg_rc}" != "2" ]]; then _gpg_fail FAIL_GPG_EXIT "semua signature kunci-hilang tetapi exit code gpg=${gpg_rc} (diharapkan 2)"; return 1; fi
    GPG_CLASS="SKIPPED_NO_PUBKEY"
    GPG_DETAIL="kunci publik penerbit ${GPG_KEYID} belum ada di keyring terisolasi (manual review)"; return 0
  fi
  if [[ "${gpg_rc}" != "0" || "${has_failure}" -eq 1 ]]; then
    _gpg_fail FAIL_GPG_EXIT "status tampak valid tetapi gpg exit code=${gpg_rc} / token FAILURE=${has_failure}; ditolak (fail-closed)"; return 1
  fi
  if [[ "${n_unpinned}" -eq 0 ]]; then
    GPG_CLASS="PASS_PINNED"; GPG_DETAIL="${n_good} signature valid; primary fingerprint ${GPG_SIGNER_FPR} dipin untuk ${fname}"
  else
    GPG_CLASS="GOODSIG_UNPINNED"
    GPG_DETAIL="${n_good} signature valid tetapi ${n_unpinned} primary fingerprint BELUM dipin untuk ${fname} (primary=${GPG_SIGNER_FPR}; signing=${GPG_SIGNING_FPR}); human review wajib"
  fi
  return 0
}

# Hapus semua GNUPGHOME sementara yang masih tercatat. Panggil dari trap EXIT/INT/TERM milik pemanggil.
gpg_verify_cleanup() {
  local d
  for d in "${_GPG_VERIFY_TMPDIRS[@]:-}"; do [[ -n "${d}" ]] && rm -rf "${d}"; done
  _GPG_VERIFY_TMPDIRS=()
}

# run_gpg_verify <asc> <artifact> <filename> <pinfile> <keys_dir>
# GNUPGHOME sementara terisolasi (0700). TIDAK mengubah errexit pemanggil. Mengisi variabel GPG_*.
run_gpg_verify() {
  local asc="$1" artifact="$2" fname="$3" pinfile="$4" keys_dir="${5:-}"
  local gh status_file rc=0 crc=0 k
  gh=$(mktemp -d) || { _gpg_fail FAIL_UNCLASSIFIED "mktemp gagal"; return 1; }
  chmod 700 "${gh}"
  _GPG_VERIFY_TMPDIRS+=("${gh}")
  status_file="${gh}/status.txt"
  if [[ -n "${keys_dir}" && -d "${keys_dir}" ]]; then
    for k in "${keys_dir}"/*.asc "${keys_dir}"/*.gpg; do
      [[ -f "${k}" ]] || continue
      if ! GNUPGHOME="${gh}" gpg --batch --no-tty --quiet --import "${k}" >/dev/null 2>&1; then
        echo "[WARN] gagal mengimpor kunci publik ${k##*/}; verifikasi dapat berakhir NO_PUBKEY" >&2
      fi
    done
  fi
  if GNUPGHOME="${gh}" gpg --batch --no-tty --status-file "${status_file}" --verify "${asc}" "${artifact}" >/dev/null 2>&1; then
    rc=0
  else
    rc=$?
  fi
  if classify_gpg_status "${status_file}" "${rc}" "${fname}" "${pinfile}"; then crc=0; else crc=$?; fi
  rm -rf "${gh}"
  return "${crc}"
}
