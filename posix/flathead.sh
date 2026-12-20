#!/bin/sh
# flathead, POSIX sh variant.
#
# One file: this script, followed by a payload that the shell never parses
# (the last statement of the script is `exit`). See posix/README.md.
#
# File layout:
#
#   launcher (this script, LLEN bytes) | zero pad to 512
#   blob 1 | zero pad to 512
#   blob 2 | zero pad to 512 ...
#   "\n"
#   index   one text line per entry: NAME TYPE MODE BLOCK LENGTH CRC SHA256
#   footer  "FLATHEAD-SH 1 LLEN NLINES\n"      (always the last line)
#
# BLOCK is the absolute 512-byte block number of the blob, so every blob can
# be cut out with dd(1) alone. CRC is cksum(1); SHA256 is "-" if the host
# that embedded the entry had no sha256 tool.
#
# Dispatch (by the name this file was started under):
#   flathead*   -> subcommands
#   otherwise   -> embedded entry of that name, else an applet of the embedded
#                  (or, failing that, host) busybox, else exit 127.
#
# Everything below must stay POSIX sh: no local, no arrays, no [[ ]], no
# process substitution, no exec -a.

set -f
# The ELF stub (if any) tells us the real file and the name it was started as.
FH_SELF_ENV=${FLATHEAD_SELF:-}; FH_ARGV0_ENV=${FLATHEAD_ARGV0:-}
unset FLATHEAD_SELF FLATHEAD_ARGV0
FH_VERSION=0.5.1
FH_NAME=flathead

errf() { printf 'flathead: %s\n' "$*" >&2; }

NL=$(printf '\n_'); NL=${NL%_}

# fh_dirname PATH: DN = dirname (no external tool).
fh_dirname() {
	case $1 in
	*/*) DN=${1%/*}; if [ -z "$DN" ]; then DN=/; fi ;;
	*) DN=. ;;
	esac
}

# ---------------------------------------------------------------- cleanup --

TMPF=; TMPIN=; RD=; RD_OWNED=; FH_AS=

fh_cleanup() {
	trap '' HUP INT TERM        # a second signal must not abort the cleanup
	if [ -n "$TMPF" ]; then rm -f "$TMPF"; fi
	if [ -n "$TMPIN" ]; then rm -f "$TMPIN"; fi
	if [ -n "$RD" ] && [ -n "$RD_OWNED" ]; then rm -rf "$RD"; fi
	return 0
}

# ---------------------------------------------------------- self location --

fh_readlink() {
	if command -v readlink >/dev/null 2>&1; then
		readlink "$1"
	else
		rl_o=$(ls -ld "$1"); printf '%s\n' "${rl_o#* -> }"
	fi
}

# fh_which NAME: WHICH = absolute path of an executable file NAME in PATH.
# (command -v is not enough: busybox ash answers with a bare applet name.)
fh_which() {
	wh_ifs=$IFS; IFS=:
	for wh_d in $PATH; do
		case $wh_d in /*) ;; *) continue ;; esac
		if [ -f "$wh_d/$1" ] && [ -x "$wh_d/$1" ]; then
			IFS=$wh_ifs; WHICH=$wh_d/$1; return 0
		fi
	done
	IFS=$wh_ifs; WHICH=
	return 1
}

# Sets SELF to the absolute path of the file that holds our payload: $0 with
# PATH lookup if needed, made absolute, symlinks followed.
fh_resolve_self() {
	if [ -n "$FH_SELF_ENV" ]; then SELF=$FH_SELF_ENV; return 0; fi
	rs_p=$0
	case $rs_p in
	*/*) ;;
	*)	if [ ! -f "$rs_p" ]; then
			if fh_which "$rs_p"; then rs_p=$WHICH; fi
		fi ;;
	esac
	case $rs_p in /*) ;; *) rs_p=$PWD/$rs_p ;; esac
	rs_i=0
	while [ -L "$rs_p" ] && [ "$rs_i" -lt 40 ]; do
		rs_t=$(fh_readlink "$rs_p")
		case $rs_t in /*) rs_p=$rs_t ;; *) rs_p=${rs_p%/*}/$rs_t ;; esac
		rs_i=$((rs_i + 1))
	done
	SELF=$rs_p
}

# ------------------------------------------------------------ archive I/O --

F=; HAS=0; LLEN=0; NIDX=0; IDX=

# fh_open FILE: read footer and index into F HAS LLEN NIDX IDX.
fh_open() {
	F=$1; HAS=0; LLEN=0; NIDX=0; IDX=
	if [ ! -r "$F" ]; then errf "$F: cannot read"; return 1; fi
	op_last=$(tail -c 256 "$F" 2>/dev/null | tail -n 1)
	case $op_last in
	"FLATHEAD-SH 1 "*)
		set -- $op_last
		LLEN=$3; NIDX=$4; HAS=1
		case $LLEN$NIDX in ''|*[!0-9]*) errf "$F: corrupt footer"; return 1 ;; esac
		if [ "$NIDX" -gt 0 ]; then
			IDX=$(tail -n $((NIDX + 1)) "$F")
			IDX=${IDX%"$NL"*}          # drop the footer line
		fi ;;
	"FLATHEAD-SH "*)
		errf "$F: trailer version is newer than this launcher supports"; return 1 ;;
	*)	op_ck=$(cksum < "$F"); set -- $op_ck; LLEN=$2 ;;
	esac
	return 0
}

# fh_lookup NAME: set E_NAME E_TYPE E_MODE E_BLK E_LEN E_CRC E_SHA.
fh_lookup() {
	while read -r E_NAME E_TYPE E_MODE E_BLK E_LEN E_CRC E_SHA; do
		if [ "$E_NAME" = "$1" ]; then return 0; fi
	done <<EOF
$IDX
EOF
	E_NAME=
	return 1
}

# fh_slice FILE BLOCK LENGTH: write LENGTH bytes starting at 512*BLOCK to
# stdout. Whole blocks with dd bs=512, the tail through a pipe with bs=1 so a
# short pipe read cannot truncate it.
fh_slice() {
	sl_q=$(($3 / 512)); sl_r=$(($3 % 512))
	if [ "$sl_q" -gt 0 ]; then
		dd if="$1" bs=512 skip="$2" count="$sl_q" 2>/dev/null
	fi
	if [ "$sl_r" -gt 0 ]; then
		dd if="$1" bs=512 skip=$(($2 + sl_q)) count=1 2>/dev/null |
			dd bs=1 count="$sl_r" 2>/dev/null
	fi
	return 0
}

# fh_pad LENGTH: zero bytes up to the next 512 boundary, to stdout.
fh_pad() {
	pd_n=$(( (512 - $1 % 512) % 512 ))
	if [ "$pd_n" -gt 0 ]; then dd if=/dev/zero bs=1 count="$pd_n" 2>/dev/null; fi
	return 0
}

fh_blocks() { BLK_N=$((($1 + 511) / 512)); }

# stdin -> sha256 hex, or "-" if the host has no sha256 tool.
fh_sha() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum | { read -r sa_h sa_r; echo "$sa_h"; }
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 | { read -r sa_h sa_r; echo "$sa_h"; }
	elif command -v openssl >/dev/null 2>&1; then
		openssl dgst -sha256 | { read -r sa_r sa_h; echo "$sa_h"; }
	else
		cat >/dev/null; echo -
	fi
}

# stdin checked against E_CRC / E_LEN, resp. E_SHA.
fh_crc_ok() { ck_o=$(cksum); set -- $ck_o; [ "$1" = "$E_CRC" ] && [ "$2" = "$E_LEN" ]; }
fh_sha_ok() {
	if [ "$E_SHA" = - ]; then return 0; fi
	sh_o=$(fh_sha)
	[ "$sh_o" = - ] || [ "$sh_o" = "$E_SHA" ]
}

valid_name() {
	case $1 in
	''|.|..|-*|*[!A-Za-z0-9._+@%,:=-]*) return 1 ;;
	esac
	[ ${#1} -le 255 ]
}

# fh_tmpfile DIR: create a private, exclusive temp file; path in TMPF.
fh_tmpfile() {
	tf_n=0
	while [ "$tf_n" -lt 100 ]; do
		TMPF=$1/.flathead-tmp.$$.$tf_n
		if ( umask 077; set -C; : > "$TMPF" ) 2>/dev/null; then return 0; fi
		tf_n=$((tf_n + 1))
	done
	TMPF=
	return 1
}

# fh_publish DEST FORCE: move TMPF to DEST. Without FORCE=1 refuse to replace.
fh_publish() {
	if [ "$2" = 1 ]; then
		mv -f "$TMPF" "$1" || return 1
	else
		if [ -e "$1" ] || [ -L "$1" ]; then
			errf "$1 exists (use -f to overwrite)"; return 1
		fi
		if ln "$TMPF" "$1" 2>/dev/null; then
			rm -f "$TMPF"
		else
			mv "$TMPF" "$1" || return 1
		fi
	fi
	TMPF=
	return 0
}

# -------------------------------------------------- run directory & stage --

fh_noexec() { # DIR: true if DIR is on a noexec mount (per /proc/mounts)
	[ -r /proc/mounts ] || return 1
	ne_d=$(cd "$1" 2>/dev/null && pwd -P) || ne_d=$1
	ne_best=0; ne_res=1
	while read -r ne_dev ne_mp ne_fs ne_opt ne_rest; do
		case $ne_mp in *\\*) continue ;; esac     # escaped (odd) mount point: ignore
		case $ne_mp in /) ne_p=/ ;; *) ne_p=$ne_mp/ ;; esac
		case $ne_d/ in "$ne_p"*) ;; *) continue ;; esac
		if [ ${#ne_mp} -ge "$ne_best" ]; then
			ne_best=${#ne_mp}
			case ,$ne_opt, in *,noexec,*) ne_res=0 ;; *) ne_res=1 ;; esac
		fi
	done < /proc/mounts
	return "$ne_res"
}

# Remove run directories of dead processes of this user (kill -9 leftovers).
fh_reap() {
	rp_uid=$(id -u)
	set +f
	for rp_d in "$1"/flathead.*; do
		[ -d "$rp_d" ] || continue
		rp_pid=${rp_d##*/flathead.}; rp_pid=${rp_pid%%.*}
		case $rp_pid in ''|*[!0-9]*) continue ;; esac
		[ "$rp_pid" = "$$" ] && continue
		kill -0 "$rp_pid" 2>/dev/null && continue
		set -- $(ls -ldn "$rp_d" 2>/dev/null)
		[ "$3" = "$rp_uid" ] && rm -rf "$rp_d"
	done
	set -f
	return 0
}

# fh_mkrundir: private 0700 dir; sets RD, RD_OWNED=1. Exec-capable bases
# first; then $HOME and the directory of this file (bare containers often have
# no /tmp and a noexec /dev/shm); noexec bases last (still fine for scripts
# that only need to be read by the embedded shell).
fh_mkrundir() {
	fh_dirname "$SELF"
	for mk_pass in exec any; do
		for mk_b in "${FLATHEAD_TMPDIR:-}" "${XDG_RUNTIME_DIR:-}" "/run/user/$(id -u)" \
		            /dev/shm "${TMPDIR:-}" /tmp /var/tmp "${HOME:-}" "$DN"; do
			if [ -z "$mk_b" ] || [ ! -d "$mk_b" ] || [ ! -w "$mk_b" ]; then continue; fi
			if [ "$mk_pass" = exec ] && fh_noexec "$mk_b"; then continue; fi
			fh_reap "$mk_b"
			mk_n=0
			while [ "$mk_n" -lt 50 ]; do
				mk_d=${mk_b%/}/flathead.$$.$mk_n
				if ( umask 077; mkdir "$mk_d" ) 2>/dev/null; then
					RD=$mk_d; RD_OWNED=1
					mkdir "$RD/x" "$RD/s" "$RD/bin" || return 1
					return 0
				fi
				mk_n=$((mk_n + 1))
			done
		done
	done
	return 1
}

# fh_need_rd: use the run directory of an enclosing `run` (shared cache), or
# make a private one that this process removes on exit.
fh_need_rd() {
	if [ -n "$RD" ]; then return 0; fi
	if [ -n "${FLATHEAD_RUNDIR:-}" ] && [ "${FLATHEAD:-}" = "$SELF" ] &&
	   [ -d "$FLATHEAD_RUNDIR" ] && [ -w "$FLATHEAD_RUNDIR" ]; then
		RD=$FLATHEAD_RUNDIR; RD_OWNED=
		mkdir -p "$RD/x" "$RD/s" 2>/dev/null
		return 0
	fi
	if fh_mkrundir; then return 0; fi
	errf "no usable temporary directory (is everything noexec? set FLATHEAD_TMPDIR)"
	return 1
}

# fh_stage NAME SUBDIR: extract the entry in E_* to $RD/SUBDIR/NAME, verified
# (CRC), mode applied. Path in STAGED. Reused if already there.
fh_stage() {
	STAGED=$RD/$2/$1
	if [ -x "$STAGED" ]; then return 0; fi
	st_t=$RD/$2/.$1.$$
	( umask 077; fh_slice "$F" "$E_BLK" "$E_LEN" > "$st_t" ) || { rm -f "$st_t"; return 1; }
	if ! fh_crc_ok < "$st_t"; then
		rm -f "$st_t"; errf "$1: payload checksum mismatch"; return 1
	fi
	chmod "$E_MODE" "$st_t" && chmod u+rx "$st_t" && mv -f "$st_t" "$STAGED" || {
		rm -f "$st_t"; errf "$1: cannot stage"; return 1; }
	return 0
}

# -------------------------------------------------------- running things --

# fh_run PROG ARGS...: run PROG; replace this shell when there is nothing to
# clean up afterwards, otherwise run it as a child and return its status.
# FH_AS (if set by the caller) is exported to that one command only: it makes
# the ELF stub act as the embedded busybox (multi-call).
fh_run() {
	fr_as=$FH_AS; FH_AS=
	if [ -z "$RD_OWNED" ] && [ -z "$TMPF$TMPIN" ]; then
		if [ -n "$fr_as" ]; then FLATHEAD_AS=$fr_as exec "$@"; fi
		exec "$@"
	fi
	if [ -n "$fr_as" ]; then FLATHEAD_AS=$fr_as "$@"; return $?; fi
	"$@"
}

# fh_exec_entry NAME ARGS...: run an embedded binary/busybox entry (E_* set).
fh_exec_entry() {
	xe_n=$1; shift
	if [ "$E_TYPE" = busybox ] && [ -n "$FH_SELF_ENV" ]; then
		FH_AS=busybox; fh_run "$SELF" "$@"; return $?
	fi
	fh_need_rd || return 1
	fh_stage "$xe_n" x || return 1
	fh_run "$STAGED" "$@"
}

# fh_bb_find: path of a busybox in BB. Embedded one first, then (unless we
# are already a fallback from one) a busybox on the host PATH.
fh_bb_find() {
	BB=
	# ELF mode: the stub is the embedded busybox when asked (FH_AS=busybox).
	BB_AS=
	if [ -n "$FH_SELF_ENV" ]; then BB=$SELF; BB_AS=busybox; return 0; fi
	if fh_lookup busybox && [ "$E_TYPE" = busybox ]; then
		fh_need_rd || return 1
		fh_stage busybox x || return 1
		BB=$STAGED
		return 0
	fi
	if [ -z "${FLATHEAD_NOHOST:-}" ]; then
		if fh_which busybox; then BB=$WHICH; BB_HOST=1; return 0; fi
	fi
	return 1
}

# fh_bb_applet NAME ARGS...: run busybox applet NAME, or exit status 127.
fh_bb_applet() {
	ba_a=$1; shift
	BB_HOST=
	if fh_bb_find && ba_l=$(FLATHEAD_AS=$BB_AS "$BB" --list 2>/dev/null) && case $NL$ba_l$NL in *"$NL$ba_a$NL"*) true ;; *) false ;; esac; then
		if [ -n "$BB_HOST" ]; then export FLATHEAD_NOHOST=1; fi
		FH_AS=$BB_AS
		fh_run "$BB" "$ba_a" "$@"
		return $?
	fi
	DP_MISS=1
	if [ -z "$DP_QUIET" ]; then errf "$ba_a: not found"; fi
	return 127
}

fh_shebang() { # FILE -> SB_INTERP SB_ARG
	SB_INTERP=; SB_ARG=
	IFS= read -r sb_l < "$1" || :
	case $sb_l in
	'#!'*)
		set -- ${sb_l#'#!'}
		if [ $# -gt 0 ]; then SB_INTERP=$1; shift; fi
		SB_ARG=$* ;;
	esac
}

fh_write_facts() { # FILE
	wf_q() { # single-quote escape: ' -> '\''
		wq_s=$1; wq_o=
		while :; do
			case $wq_s in
			*\'*) wq_o=$wq_o${wq_s%%\'*}"'\\''"; wq_s=${wq_s#*\'} ;;
			*) break ;;
			esac
		done
		printf '%s' "$wq_o$wq_s"
	}
	wf_arch=$(uname -m)
	case $wf_arch in x86_64) wf_arch=amd64 ;; aarch64) wf_arch=arm64 ;; esac
	wf_id=; wf_vid=
	if [ -r /etc/os-release ]; then
		wf_id=$( . /etc/os-release >/dev/null 2>&1; printf '%s' "${ID:-}" )
		wf_vid=$( . /etc/os-release >/dev/null 2>&1; printf '%s' "${VERSION_ID:-}" )
	fi
	wf_init=
	read -r wf_init < /proc/1/comm 2>/dev/null || wf_init=
	wf_libc=unknown
	set +f
	for wf_f in /lib/ld-musl-*.so.1 /usr/lib/ld-musl-*.so.1; do
		if [ -e "$wf_f" ]; then wf_libc=musl; break; fi
	done
	if [ "$wf_libc" = unknown ]; then
		for wf_f in /lib64/ld-linux-*.so.* /lib/ld-linux-*.so.* /lib/*-linux-gnu/ld-linux-*.so.*; do
			if [ -e "$wf_f" ]; then wf_libc=glibc; break; fi
		done
	fi
	set -f
	{
		printf "ARCH='%s'\n" "$(wf_q "$wf_arch")"
		printf "KERNEL='%s'\n" "$(wf_q "$(uname -r)")"
		printf "EUID='%s'\n" "$(id -u)"
		printf "ID='%s'\n" "$(wf_q "$wf_id")"
		printf "VERSION_ID='%s'\n" "$(wf_q "$wf_vid")"
		printf "INIT='%s'\n" "$(wf_q "$wf_init")"
		printf "LIBC='%s'\n" "$wf_libc"
		printf "EXEC_METHOD='extract'\n"
	} > "$1"
}

# fh_run_script NAME ARGS...: the `run` flow. Private run dir, bin/ of
# symlinks to embedded tools first on PATH, facts file, CA bundle.
RUN_DRY=0
fh_run_script() {
	rn_n=$1; shift
	if ! fh_lookup "$rn_n"; then errf "$rn_n: not found"; return 127; fi
	if [ "$E_TYPE" != script ]; then errf "$rn_n: not a script (type $E_TYPE)"; return 2; fi

	if [ -n "${FLATHEAD_RUNDIR:-}" ] && [ "${FLATHEAD:-}" = "$SELF" ] && [ -d "$FLATHEAD_RUNDIR" ]; then
		fh_need_rd || return 1      # nested: share the outer run dir and env
	else
		if ! fh_mkrundir; then
			errf "no usable temporary directory (is everything noexec? set FLATHEAD_TMPDIR)"
			return 1
		fi
		while read -r rn_e rn_t rn_rest; do
			case $rn_e:$rn_t in flathead.sh:*) ;; *:binary|*:script|*:busybox) ln -s "$SELF" "$RD/bin/$rn_e" ;; esac
		done <<EOF
$IDX
EOF
		fh_write_facts "$RD/facts.env"
		PATH=$RD/bin:$PATH
		FLATHEAD=$SELF; FLATHEAD_RUNDIR=$RD; FLATHEAD_BIN=$RD/bin; FLATHEAD_FACTS=$RD/facts.env
		export PATH FLATHEAD FLATHEAD_RUNDIR FLATHEAD_BIN FLATHEAD_FACTS
		if fh_lookup cacert.pem && [ "$E_TYPE" = data ]; then
			( umask 077; fh_slice "$F" "$E_BLK" "$E_LEN" > "$RD/cacert.pem" )
			CURL_CA_BUNDLE=$RD/cacert.pem; SSL_CERT_FILE=$RD/cacert.pem
			export CURL_CA_BUNDLE SSL_CERT_FILE
		fi
		fh_lookup "$rn_n"
		if [ "$RUN_DRY" = 1 ]; then FLATHEAD_DRY_RUN=1; export FLATHEAD_DRY_RUN; fi
	fi

	fh_stage "$rn_n" s || return 1
	rn_script=$STAGED
	fh_shebang "$rn_script"
	# Shell scripts run under the embedded busybox ash when there is one, so
	# they behave the same on every host.
	rn_bb=
	case $SB_INTERP:$SB_ARG in
	:|/bin/sh:*|/bin/ash:*|/usr/bin/env:sh|/usr/bin/env:ash|/usr/bin/env:busybox)
		if [ -n "$FH_SELF_ENV" ]; then
			rn_bb=$SELF
		elif fh_lookup busybox && [ "$E_TYPE" = busybox ]; then
			fh_stage busybox x && rn_bb=$STAGED
			fh_lookup "$rn_n"
		fi ;;
	esac
	if [ -n "$rn_bb" ]; then
		if [ -n "$FH_SELF_ENV" ]; then FH_AS=busybox; fi
		fh_run "$rn_bb" ash "$rn_script" "$@"; return $?
	fi
	rn_i=${SB_INTERP:-/bin/sh}
	if ! command -v "$rn_i" >/dev/null 2>&1; then
		errf "$rn_n: interpreter $rn_i not found"; return 127
	fi
	if [ -n "$SB_ARG" ]; then
		fh_run "$rn_i" "$SB_ARG" "$rn_script" "$@"
	else
		fh_run "$rn_i" "$rn_script" "$@"
	fi
}

# fh_dispatch NAME ARGS...: embedded entry, else busybox applet, else 127.
fh_dispatch() {
	dp_n=$1; shift
	if fh_lookup "$dp_n"; then
		case $E_TYPE in
		binary|busybox) fh_exec_entry "$dp_n" "$@"; return $? ;;
		script) fh_run_script "$dp_n" "$@"; return $? ;;
		*) errf "$dp_n: not executable (type $E_TYPE)"; return 126 ;;
		esac
	fi
	fh_bb_applet "$dp_n" "$@"
}

# ------------------------------------------------------------ subcommands --

cmd_help() {
	if [ "$HAS" = 1 ]; then ch_t=1; else ch_t=none; fi
	cat <<EOF
flathead-sh $FH_VERSION (trailer version $ch_t, $NIDX entries)

usage: flathead COMMAND [args]

  list                          show embedded entries
  verify                        check every entry checksum
  busybox [applet [args]]       list applets, or run one
  embed [-t type] [-m mode] [-l LICENSE] [-b BASE] [-o OUT] NAME FILE
                                (FILE '-' reads stdin)
                                add or replace an entry
  execute NAME [args]           run an embedded binary
  run [--dry-run] NAME [args]   run an embedded script
  license NAME                  print the license stored with an entry
  extract [-f] NAME DEST        write an entry to DEST ('-' = stdout)
  stripped [-f] DEST            write the launcher without its payload
  --version, -V                 print the version

Invoked under another name (symlink), flathead runs the embedded entry or
busybox applet of that name.
EOF
}

cmd_list() {
	if [ "$HAS" != 1 ]; then echo "no payload trailer"; return 0; fi
	while read -r l_n l_t l_m l_b l_l l_c l_s; do
		[ -n "$l_n" ] || continue
		if [ "$l_s" = - ]; then l_s=crc:$l_c; fi
		printf '%-24s %-8s %10d  %s  %.12s\n' "$l_n" "$l_t" "$l_l" "$l_m" "$l_s"
	done <<EOF
$IDX
EOF
}

cmd_verify() {
	vf_bad=0
	while read -r E_NAME E_TYPE E_MODE E_BLK E_LEN E_CRC E_SHA; do
		[ -n "$E_NAME" ] || continue
		if fh_slice "$F" "$E_BLK" "$E_LEN" | fh_crc_ok &&
		   fh_slice "$F" "$E_BLK" "$E_LEN" | fh_sha_ok; then
			printf 'ok   %s\n' "$E_NAME"
		else
			printf 'FAIL %s\n' "$E_NAME"; vf_bad=$((vf_bad + 1))
		fi
	done <<EOF
$IDX
EOF
	if [ "$vf_bad" -gt 0 ]; then errf "$vf_bad entries failed verification"; return 1; fi
	return 0
}

cmd_busybox() {
	BB_HOST=
	if ! fh_bb_find; then errf "no busybox embedded"; return 1; fi
	if [ -n "$BB_HOST" ]; then export FLATHEAD_NOHOST=1; fi
	if [ $# -eq 0 ]; then set -- --list; fi
	FH_AS=$BB_AS
	fh_run "$BB" "$@"
}

cmd_execute() {
	if [ $# -lt 1 ]; then errf "usage: flathead execute NAME [args]"; return 2; fi
	ex_n=$1; shift
	if ! fh_lookup "$ex_n"; then errf "$ex_n: not found"; return 127; fi
	case $E_TYPE in
	binary|busybox) ;;
	*) errf "$ex_n: not a binary (type $E_TYPE)"; return 2 ;;
	esac
	fh_exec_entry "$ex_n" "$@"
}

cmd_run() {
	RUN_DRY=0
	while [ $# -gt 0 ]; do
		case $1 in
		--dry-run) RUN_DRY=1; shift ;;
		-v|--verbose|--force) shift ;;   # preflight options: accepted, nothing to do
		--check-only) errf "--check-only: no preflight in the POSIX variant"; return 2 ;;
		--) shift; break ;;
		-*) errf "run: unknown option $1"; return 2 ;;
		*) break ;;
		esac
	done
	if [ $# -lt 1 ]; then errf "usage: flathead run [--dry-run] NAME [args]"; return 2; fi
	rc_n=$1; shift
	fh_run_script "$rc_n" "$@"
}

cmd_extract() {
	ee_f=0
	OPTIND=1
	while getopts f ee_o; do
		case $ee_o in f) ee_f=1 ;; *) ee_f=bad ;; esac
	done
	shift $((OPTIND - 1))
	if [ "$ee_f" = bad ] || [ $# -ne 2 ]; then
		errf "usage: flathead extract [-f] NAME DEST   (DEST '-' writes to stdout)"; return 2
	fi
	if ! fh_lookup "$1"; then errf "$1: no such entry"; return 1; fi
	ee_dest=$2
	if [ "$ee_dest" = - ]; then fh_slice "$F" "$E_BLK" "$E_LEN"; return 0; fi
	if [ -d "$ee_dest" ]; then ee_dest=${ee_dest%/}/$E_NAME; fi
	fh_dirname "$ee_dest"; ee_dir=$DN
	fh_tmpfile "$ee_dir" || { errf "extract: cannot create a file in $ee_dir"; return 1; }
	fh_slice "$F" "$E_BLK" "$E_LEN" > "$TMPF" || { errf "extract: write failed"; return 1; }
	if ! fh_crc_ok < "$TMPF"; then errf "$E_NAME: payload checksum mismatch"; return 1; fi
	chmod "$E_MODE" "$TMPF" || return 1
	fh_publish "$ee_dest" "$ee_f" || return 1
}

cmd_stripped() {
	sp_f=0
	OPTIND=1
	while getopts f sp_o; do
		case $sp_o in f) sp_f=1 ;; *) sp_f=bad ;; esac
	done
	shift $((OPTIND - 1))
	if [ "$sp_f" = bad ] || [ $# -ne 1 ]; then errf "usage: flathead stripped [-f] DEST"; return 2; fi
	fh_dirname "$1"; sp_dir=$DN
	# ELF mode (a flathead.sh entry exists): the stub plus flathead.sh and the
	# busybox it runs on (with its license, if there is one). Shell mode: the script alone, no payload.
	if fh_lookup flathead.sh; then
		fh_begin_out "$sp_dir" || return 1
		while read -r o_name o_type o_mode o_blk o_len o_crc o_sha; do
			case $o_name in flathead.sh|busybox|busybox.license) fh_put_old ;; esac
		done <<EOF
$IDX
EOF
		fh_finish_out "$1" "$sp_f" || return 1
	else
		fh_tmpfile "$sp_dir" || { errf "stripped: cannot create a file in $sp_dir"; return 1; }
		fh_slice "$F" 0 "$LLEN" > "$TMPF" || return 1
		chmod 755 "$TMPF" || return 1
		fh_publish "$1" "$sp_f" || return 1
	fi
}

cmd_license() {
	if [ $# -ne 1 ]; then errf "usage: flathead license NAME"; return 2; fi
	if ! fh_lookup "$1"; then errf "$1: not found"; return 127; fi
	if ! fh_lookup "$1.license"; then errf "$1: no license embedded"; return 1; fi
	fh_slice "$F" "$E_BLK" "$E_LEN"
}

# ------------------------------------------------------------------ embed --

NEWIDX=; NN=0; EM_CUR=0

fh_idx_add() { # name type mode len crc sha
	NEWIDX="$NEWIDX$1 $2 $3 $EM_CUR $4 $5 $6
"
	fh_blocks "$4"; EM_CUR=$((EM_CUR + BLK_N)); NN=$((NN + 1))
}

fh_put_old() { # uses the loop variables o_*
	fh_slice "$F" "$o_blk" "$o_len" >> "$TMPF"
	fh_pad "$o_len" >> "$TMPF"
	fh_idx_add "$o_name" "$o_type" "$o_mode" "$o_len" "$o_crc" "$o_sha"
}

fh_put_file() { # name type mode file
	pf_name=$1; pf_type=$2; pf_mode=$3; pf_file=$4
	pf_ck=$(cksum < "$pf_file"); set -- $pf_ck; pf_crc=$1; pf_len=$2
	pf_sha=$(fh_sha < "$pf_file")
	cat "$pf_file" >> "$TMPF"
	fh_pad "$pf_len" >> "$TMPF"
	fh_idx_add "$pf_name" "$pf_type" "$pf_mode" "$pf_len" "$pf_crc" "$pf_sha"
}

# fh_begin_out DIR: new output (TMPF) holding this file's launcher.
fh_begin_out() {
	fh_tmpfile "$1" || { errf "cannot create a temp file in $1"; return 1; }
	fh_slice "$F" 0 "$LLEN" >> "$TMPF"
	fh_pad "$LLEN" >> "$TMPF"
	fh_blocks "$LLEN"; EM_CUR=$BLK_N
	NEWIDX=; NN=0
}

# fh_finish_out DEST FORCE: index + footer, then move into place.
fh_finish_out() {
	{
		printf '\n'
		printf '%s' "$NEWIDX"
		printf 'FLATHEAD-SH 1 %s %s\n' "$LLEN" "$NN"
	} >> "$TMPF"
	chmod 755 "$TMPF" || return 1
	fh_publish "$1" "$2" || { errf "cannot write $1"; return 1; }
}

em_usage() {
	errf "usage: flathead embed [-t type] [-m mode] [-l LICENSE] [-b BASE] [-o OUT] NAME FILE"
}

cmd_embed() {
	em_t=; em_m=; em_out=; em_lic=; em_base=
	OPTIND=1
	while getopts t:m:o:l:b: em_o; do
		case $em_o in
		t) em_t=$OPTARG ;; m) em_m=$OPTARG ;; o) em_out=$OPTARG ;;
		l) em_lic=$OPTARG ;; b) em_base=$OPTARG ;;
		*) em_usage; return 2 ;;
		esac
	done
	shift $((OPTIND - 1))
	if [ $# -ne 2 ]; then em_usage; return 2; fi
	em_name=$1; em_file=$2
	if ! valid_name "$em_name"; then
		errf "invalid entry name '$em_name' (letters, digits and . _ + @ % , : = - only; max 255)"
		return 2
	fi
	if [ -n "$em_base" ]; then fh_open "$em_base" || return 1; fi
	em_dest=${em_out:-${em_base:-$SELF}}
	fh_dirname "$em_dest"; em_dir=$DN

	if [ "$em_file" = - ]; then
		fh_tmpfile "$em_dir" || { errf "cannot create a temp file in $em_dir"; return 1; }
		TMPIN=$TMPF; TMPF=
		cat > "$TMPIN" || return 1
		em_src=$TMPIN
	else
		if [ ! -f "$em_file" ] || [ ! -r "$em_file" ]; then errf "$em_file: cannot read"; return 1; fi
		em_src=$em_file
	fi
	if [ -n "$em_lic" ] && { [ ! -f "$em_lic" ] || [ ! -r "$em_lic" ]; }; then
		errf "$em_lic: cannot read"; return 1
	fi

	if [ -z "$em_t" ]; then
		em_hd=$(dd if="$em_src" bs=4 count=1 2>/dev/null)
		case $em_name:$em_hd in
		busybox:*) em_t=busybox ;;
		*:"$(printf '\177ELF')") em_t=binary ;;
		*:'#!'*) em_t=script ;;
		*) em_t=data ;;
		esac
	fi
	case $em_t in
	binary|script|data|busybox) ;;
	*) errf "unknown entry type '$em_t' (want binary, script, data, busybox)"; return 2 ;;
	esac
	if [ "$em_t" = busybox ] && [ "$em_name" != busybox ]; then
		errf "a busybox entry must be named 'busybox'"; return 2
	fi
	if [ "$em_name" = busybox ] && [ "$em_t" != busybox ]; then
		errf "the name 'busybox' is reserved for the busybox type"; return 2
	fi
	if [ -z "$em_m" ]; then
		if [ "$em_t" = data ]; then em_m=0644; else em_m=0755; fi
	fi
	case $em_m in
	[0-7][0-7][0-7]|[0-7][0-7][0-7][0-7]) em_m=$(printf '%04o' "0$em_m") ;;
	*) errf "bad mode '$em_m'"; return 2 ;;
	esac

	fh_begin_out "$em_dir" || return 1
	em_main=0; em_licd=0; em_ln=$em_name.license
	while read -r o_name o_type o_mode o_blk o_len o_crc o_sha; do
		[ -n "$o_name" ] || continue
		if [ "$o_name" = "$em_name" ]; then
			fh_put_file "$em_name" "$em_t" "$em_m" "$em_src"; em_main=1
		elif [ -n "$em_lic" ] && [ "$o_name" = "$em_ln" ]; then
			fh_put_file "$em_ln" data 0644 "$em_lic"; em_licd=1
		else
			fh_put_old
		fi
	done <<EOF
$IDX
EOF
	if [ "$em_main" = 0 ]; then fh_put_file "$em_name" "$em_t" "$em_m" "$em_src"; fi
	if [ -n "$em_lic" ] && [ "$em_licd" = 0 ]; then fh_put_file "$em_ln" data 0644 "$em_lic"; fi
	fh_finish_out "$em_dest" 1
}

# ------------------------------------------------------------------- main --

fh_main() {
	name=${FH_ARGV0_ENV:-$0}; name=${name##*/}
	while :; do case $name in -*) name=${name#-} ;; *) break ;; esac; done
	fh_resolve_self
	fh_open "$SELF" || return 1

	# A name beginning with "flathead" is the CLI. Any other name selects an
	# embedded entry, then a busybox applet. If neither exists and the name
	# is the file's own (a renamed copy such as "fh"), fall back to the CLI;
	# for any other name (a symlink) that is an error, exit 127.
	case $name in
	flathead*) ;;
	*)	DP_MISS=; DP_QUIET=
		if [ "$name" = "${SELF##*/}" ]; then DP_QUIET=1; fi
		fh_dispatch "$name" "$@"; fm_rc=$?
		if [ -z "$DP_MISS" ] || [ -z "$DP_QUIET" ]; then return $fm_rc; fi ;;
	esac

	if [ $# -eq 0 ]; then cmd_help; return 0; fi
	fm_c=$1; shift
	case $fm_c in
	-V|--version) echo "flathead-sh $FH_VERSION" ;;
	help|-h|--help) cmd_help ;;
	list) cmd_list ;;
	verify) cmd_verify ;;
	busybox) cmd_busybox "$@" ;;
	embed) cmd_embed "$@" ;;
	execute) cmd_execute "$@" ;;
	run) cmd_run "$@" ;;
	extract) cmd_extract "$@" ;;
	license) cmd_license "$@" ;;
	stripped) cmd_stripped "$@" ;;
	*) errf "unknown command '$fm_c' (try 'flathead help')"; return 2 ;;
	esac
}

# The first signal disarms the others, so a second one cannot cut cleanup short.
fh_sig() { trap "" HUP INT TERM; fh_cleanup; exit "$1"; }
trap fh_cleanup EXIT
trap 'fh_sig 129' HUP
trap 'fh_sig 130' INT
trap 'fh_sig 143' TERM
fh_main "$@"; exit $?
