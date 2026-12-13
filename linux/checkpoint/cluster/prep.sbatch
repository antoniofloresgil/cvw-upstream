#!/bin/bash
#SBATCH --job-name=wally-prep
#SBATCH --cpus-per-task=1
#SBATCH --mem-per-cpu=2G
#SBATCH --time=2-00:00:00
# SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
# Profile and checkpoints of one staged benchmark on a cluster node (cluster.sh prep), so the PC does not run QEMU:
# profile.sh (QEMU + roibbv + SimPoint) and checkpoint.sh (QEMU + roickpt + mkrestore.py) in the QEMU image, in
# node-local $TMPDIR.  Results stay on the cluster (the group's): the profile in $REF/prof/<bench>/ and each checkpoint
# in $REF/ckpt/<bench>/<k>/ with its RAM compressed (ram.bin.zst, compressed while QEMU goes on to the next point) and
# the start of the region in $REF/ckpt/<bench>-ref/0/ (as prepare.sh, for a later whole-region run).
# Task N = line N of $LIST (a benchmark of $REF/stage/).  Environment: REF, QSIF, LIST, RAM_MIB, INTERVAL, MAXK, WARMUP.
set -uo pipefail
: "${REF:?REF}" "${QSIF:?QSIF}" "${LIST:?LIST}"
RAM_MIB=${RAM_MIB:-1024} INTERVAL=${INTERVAL:-10000000} MAXK=${MAXK:-30}
WARMUP=${WARMUP:-5000000}   # each checkpoint this many instructions before its interval, to fill the caches and predictors
export PATH=$HOME/opt/apptainer-el7/bin:$PATH
B=$(sed -n "${SLURM_ARRAY_TASK_ID}p" "$LIST"); [ -n "$B" ] || { echo "no line $SLURM_ARRAY_TASK_ID in $LIST"; exit 1; }
D=${TMPDIR:-/tmp}/wally-prep-$SLURM_JOB_ID-$SLURM_ARRAY_TASK_ID
P=$REF/prof/$B C=$REF/ckpt/$B
mkdir -p "$D" "$P" "$C"
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$D"' EXIT
echo "== $(date -Is) host=$(hostname) $B ($(cat "$REF/stage/$B/workload" 2>/dev/null)) RAM_MIB=$RAM_MIB"
[ -f "$C/.done" ] && { echo "already done"; exit 0; }
Q() { apptainer exec --cleanenv --bind "$D" --bind "$REF" --env RAM_MIB="$RAM_MIB",IMAGES="$REF/images",TMPDIR="$D" "$QSIF" "$@"; }
FLOW=$REF/flow/linux/checkpoint

# profile (skipped if an earlier task of this benchmark finished it)
if [ ! -f "$P/app.simpoints" ]; then
  /usr/bin/time -v -o "$D/profile-time.log" bash -c "$(declare -f Q); D=$D REF=$REF RAM_MIB=$RAM_MIB QSIF=$QSIF; \
      Q bash $FLOW/profile.sh $REF/stage $B $D/prof $INTERVAL $MAXK" > "$D/profile.out" 2>&1
  rc=$?
  cp "$D/profile.out" "$D/profile-time.log" "$P/"
  cp "$D/prof/qemu.log" "$P/" 2>/dev/null
  grep -E "Elapsed|Maximum resident" "$D/profile-time.log"
  [ $rc = 0 ] || { echo "PROFILE FAILED rc=$rc"; tail -5 "$D/profile.out"; exit 3; }
  if grep -a "@@SPEC-CMD" "$D/prof/qemu.log" | grep -qv "rc=0"; then echo "A COMMAND FAILED IN QEMU"; grep -a "@@SPEC-CMD" "$D/prof/qemu.log"; exit 3; fi
  for f in app.simpoints app.weights overlay.cpio wally-virt.dtb ram_mib; do cp "$D/prof/$f" "$P/"; done
  zstd -q -T1 -19 "$D/prof/app.bb" -o "$P/app.bb.zst" 2>/dev/null || Q zstd -q -T1 -19 "$D/prof/app.bb" -o "$P/app.bb.zst"
else
  mkdir -p "$D/prof" && cp "$P"/{app.simpoints,app.weights,overlay.cpio,wally-virt.dtb,ram_mib,qemu.log} "$D/prof/"
fi
REGION=$(grep -a -o "[0-9]* in the ROI" "$P/qemu.log" | grep -o "^[0-9]*")
echo "region $REGION instructions, $(wc -l < "$P/app.simpoints") points"

# compress each checkpoint's RAM as soon as roickpt has written it (info.txt comes after ram.bin)
squeeze() {
  local out=$1 dest=$2 last=0
  while true; do
    [ -f "$out/.stop" ] && last=1   # QEMU has ended: this pass is the last one and sees every checkpoint
    for d in "$out"/*/; do
      k=$(basename "$d")
      if [ -f "$d/info.txt" ] && [ -f "$d/ram.bin" ]; then
        mkdir -p "$dest/$k"
        Q zstd -q -T1 -3 --rm "$d/ram.bin" -o "$dest/$k/ram.bin.zst.part" && mv "$dest/$k/ram.bin.zst.part" "$dest/$k/ram.bin.zst"
      fi
    done
    [ $last = 1 ] && return
    sleep 10
  done
}
take() {  # take <points file or ""> <checkpoint dir on the cluster>
  local pts=$1 dest=$2 out=$D/ckpt-$(basename "$2")
  mkdir -p "$out" "$dest"
  squeeze "$out" "$dest" &
  local sq=$!
  /usr/bin/time -v -o "$out.time.log" bash -c "$(declare -f Q); D=$D REF=$REF RAM_MIB=$RAM_MIB QSIF=$QSIF; \
      Q env ${pts:+POINTS=$pts} bash $FLOW/checkpoint.sh $D/prof $out $WARMUP" > "$out.out" 2>&1
  local rc=$?
  touch "$out/.stop"; wait $sq
  cp "$out.out" "$out.time.log" "$dest/"; cp "$out/qemu.log" "$dest/" 2>/dev/null
  grep -E "Elapsed|Maximum resident" "$out.time.log"
  [ $rc = 0 ] || { echo "CHECKPOINTS FAILED rc=$rc ($dest)"; tail -5 "$out.out"; return 3; }
  for d in "$out"/*/; do   # state.txt only now: roickpt appends stimecmp at the next timer interrupt
    k=$(basename "$d"); mkdir -p "$dest/$k"
    cp "$d"/{state.txt,info.txt,bootmem.bin,restore.S} "$dest/$k/"
    [ -f "$dest/$k/ram.bin.zst" ] || { echo "NO ram.bin.zst for $dest/$k"; return 3; }
  done
}
if [ ! -f "$C-ref/.done" ]; then
  echo "0 0" > "$D/ref.points"
  take "$D/ref.points" "$C-ref" || exit 3
  echo "region_instructions $REGION" >> "$C-ref/0/info.txt"; touch "$C-ref/.done"
fi
take "" "$C" || exit 3
touch "$C/.done"
echo "$(date -Is) OK $B: $(ls -d "$C"/*/ | wc -l) checkpoints, $(du -sh "$C" | cut -f1)"
