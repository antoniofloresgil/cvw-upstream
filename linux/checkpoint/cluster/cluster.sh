#!/bin/bash
# SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
# Run Wally's checkpoints on a Slurm cluster; run on the PC, with ssh access to the cluster's login node (HOST).
#   cluster.sh image                     pull the Apptainer image (Verilator's, pinned) into ~/wally/wally-sim.sif
#   cluster.sh build                     copy the sources, build the buildroot simulator in the image (once per source hash;
#                                        AFTER=<job id> waits for that job, e.g. the image's)
#   cluster.sh submit <bench>...         one array task per checkpoint of $WROOT/<bench>/ (THROTTLE, TIME, LIMIT, EXTRA;
#                                        MTIME=100: time follows the instructions, as measure.py --time-insns 100)
#   cluster.sh reference <bench>...      the whole region of each benchmark from $WROOT/<bench>-ref/0 (prepare.sh)
#   cluster.sh fetch <bench>...          bring the logs back next to the checkpoints; then measure.py <dir> reads them
#   cluster.sh status                    the jobs in the queue and the finished points
# The checkpoints (SPEC data) never leave the PC except into a node's $TMPDIR for one task: they live in
# $WROOT (default ~/wally-checkpoints), which the cluster reads through the read-only rrsync key.
# The nodes reach the PC as $PC (default: the contents of ~/.wally-cluster-pc).
# On the cluster everything is under ~/wally: slurm/ (these scripts), src/<hash>/, bin/<hash>/, lists/, results/, logs/.
# Checkpoints made on the cluster itself (SPEC ref inputs, 1 GiB of RAM; they stay there, under ~/wally/ref/):
#   cluster.sh qemu-image                build wally-qemu (QEMU + SimPoint, qemu.Dockerfile) here and convert it there
#   cluster.sh ref-setup <stage dir>     copy the staged benchmarks (profile.sh's stage dir), the Linux images and the flow
#   cluster.sh prep <bench>...           one task per benchmark: profile, SimPoint and checkpoints (prep.sbatch)
#   CONF=buildroot1g cluster.sh build    the simulator of the 1 GiB configuration
#   CKROOT=ref cluster.sh submit <bench>...   run the checkpoints of ~/wally/ref/ckpt/<bench>/ (RAM_MIB=1024)
#   CKROOT=ref WROOT=<dir> cluster.sh fetch <bench>...   their logs and info.txt into <dir>/<bench>/<k>/ (summary.py --suffix '')
# CONF (default buildroot): the Wally configuration; QOS (default normal): the Slurm QOS of every job submitted;
# HOST: the login node (an ssh host name, required); PARTITION: the Slurm partition (default: the cluster's);
# RESDIR (default results): where submit and fetch keep the logs on the cluster, e.g. to run the same checkpoints on another build.
set -euo pipefail
[ $# -ge 1 ] || { sed -n '2,25p' "$0" | sed 's/^# \?//'; exit 1; }
HERE=$(dirname "$(realpath "$0")")
WALLY=${WALLY:-$(realpath "$HERE/../../..")}
WROOT=${WROOT:-$HOME/wally-checkpoints}
HOST=${HOST:?set HOST to the cluster login node (an ssh host name)}
SBATCH_OPTS=${PARTITION:+--partition=$PARTITION}
DIGEST=sha256:4468451a80d32c6b83a148380f0634477bd0c21417f8acce4d3237565244452e   # verilator/verilator:v5.036
R='$HOME/wally'                       # expanded on the cluster
THROTTLE=${THROTTLE:-16} TIME=${TIME:-2:00:00}
# user@address under which the compute nodes reach the PC (kept out of the repository)
PC=${PC:-$(cat ~/.wally-cluster-pc 2>/dev/null || true)}
CONF=${CONF:-buildroot} QOS=${QOS:-normal} RESDIR=${RESDIR:-results}
case $CONF in buildroot1g) RAM_MIB=${RAM_MIB:-1024} ;; *) RAM_MIB=${RAM_MIB:-256} ;; esac
QSIF=$R/wally-qemu.sif REF=$R/ref

remote() { ssh "$HOST" "$@"; }
scripts() { remote "mkdir -p ~/wally/slurm ~/wally/lists ~/wally/results ~/wally/logs ~/wally/src ~/wally/bin" &&
            rsync -a "$HERE"/*.sbatch "$HOST:wally/slurm/"; }
sources() { (cd "$WALLY" && { git ls-files src testbench config sim/verilator/Makefile sim/verilator/wrapper.c; \
                              ls config/deriv/$CONF/*; } | sort -u); }
srchash() { (cd "$WALLY" && sources | xargs sha256sum | sha256sum | cut -c1-12); }

case $1 in
image)
    scripts
    remote "cd ~/wally/slurm && sbatch --parsable $SBATCH_OPTS --output=$R/logs/%x-%j.out --export=ALL,SIF=$R/wally-sim.sif,DIGEST=$DIGEST image.sbatch"
    ;;
build)
    scripts
    h=$(srchash)
    remote "mkdir -p ~/wally/src/$h"
    (cd "$WALLY" && sources | rsync -a --files-from=- . "$HOST:wally/src/$h/")
    remote "cd ~/wally/slurm && sbatch --parsable $SBATCH_OPTS --qos=$QOS --output=$R/logs/%x-%j.out ${AFTER:+--dependency=afterok:$AFTER} \
            --export=ALL,SIF=$R/wally-sim.sif,SRC=$R/src/$h,BIN=$R/bin/$h,CONF=$CONF build.sbatch"
    echo "$CONF source hash $h: the array uses ~/wally/bin/$h once the build job says BUILD OK"
    ;;
qemu-image)
    # built on the PC (docker), converted to SIF on the login node at low priority
    t=$(mktemp -d)
    (cd "$HERE" && nice -n 19 docker build -q -f qemu.Dockerfile -t wally-qemu:11.0.2 .)
    docker save wally-qemu:11.0.2 > "$t/wally-qemu.tar"
    remote "mkdir -p ~/wally/tmp"; rsync -a --compress "$t/wally-qemu.tar" "$HOST:wally/tmp/"; rm -rf "$t"
    remote 'export PATH=$HOME/opt/apptainer-el7/bin:$PATH APPTAINER_CACHEDIR=$HOME/.apptainer/cache APPTAINER_TMPDIR=$HOME/.apptainer/tmp;
            mkdir -p $APPTAINER_CACHEDIR $APPTAINER_TMPDIR; cd ~/wally &&
            nice -n 19 apptainer build -F wally-qemu.sif docker-archive://$HOME/wally/tmp/wally-qemu.tar && rm -f tmp/wally-qemu.tar &&
            apptainer exec --cleanenv wally-qemu.sif qemu-system-riscv64 --version | head -1'
    ;;
ref-setup)
    # SPEC files (the stage) go to the group's cluster, where the checkpoints made from them also stay
    shift; [ $# -eq 1 ] || { echo "ref-setup <stage dir>" >&2; exit 1; }
    IMAGES=${IMAGES:-$RISCV/buildroot/output/images}
    remote "mkdir -p ~/wally/ref/stage ~/wally/ref/images ~/wally/ref/flow/linux ~/wally/ref/prof ~/wally/ref/ckpt"
    rsync -a --delete "$1/" "$HOST:wally/ref/stage/"
    rsync -aL "$IMAGES/fw_jump.bin" "$IMAGES/Image" "$HOST:wally/ref/images/"
    rsync -a --delete --exclude=__pycache__ --exclude=cluster "$WALLY/linux/checkpoint" "$WALLY/linux/devicetree" "$HOST:wally/ref/flow/linux/"
    remote "ls ~/wally/ref/stage; du -sh ~/wally/ref/stage"
    ;;
prep)
    shift; [ $# -ge 1 ] || { echo "prep <bench>..." >&2; exit 1; }
    remote "test -f ~/wally/wally-qemu.sif" || { echo "no ~/wally/wally-qemu.sif: run cluster.sh qemu-image" >&2; exit 1; }
    name=prep-$(date +%Y%m%d-%H%M%S)
    scripts
    printf '%s\n' "$@" | ssh "$HOST" "cat > ~/wally/lists/$name.txt"
    remote "cd ~/wally/slurm && sbatch --parsable $SBATCH_OPTS --qos=$QOS --array=1-$#%${THROTTLE} --output=$R/logs/%x-%A_%a.out \
            --export=ALL,REF=$REF,QSIF=$QSIF,LIST=$R/lists/$name.txt,RAM_MIB=$RAM_MIB,INTERVAL=${INTERVAL:-10000000},MAXK=${MAXK:-30},WARMUP=${WARMUP:-5000000} \
            prep.sbatch"
    echo "$# benchmarks ($name), RAM $RAM_MIB MiB"
    ;;
submit)
    shift; [ $# -ge 1 ] || { echo "submit <bench>..." >&2; exit 1; }
    [ -n "$PC" ] || [ -n "${CKROOT:-}" ] || { echo "set PC=user@address of this PC, or write it to ~/.wally-cluster-pc" >&2; exit 1; }
    h=${BUILD:-$(srchash)}
    remote "test -x ~/wally/bin/$h/Vtestbench" || { echo "no ~/wally/bin/$h/Vtestbench on $HOST: run cluster.sh build" >&2; exit 1; }
    name=$(IFS=+; echo "$*")-$(date +%Y%m%d-%H%M%S)
    list=$(mktemp)
    if [ -n "${CKROOT:-}" ]; then   # checkpoints on the cluster (prep.sbatch): ~/wally/ref/ckpt/<bench>/<k>/
        ck='$HOME/wally/ref/ckpt'
        remote "cd ~/wally/ref/ckpt && for b in $*; do for d in \$b/*/; do
                  [ -f \$d/info.txt ] && [ -f \$d/ram.bin.zst ] && [ -f \$d/bootmem.bin ] && echo \${d%/}; done; done" |
            sort -t/ -k1,1 -k2,2n > "$list"
    else
        for b in "$@"; do
            for d in "$WROOT/$b"/*/; do
                [ -f "$d/info.txt" ] && [ -f "$d/ram.bin" ] && [ -f "$d/bootmem.bin" ] && echo "$b/$(basename "$d")"
            done
        done | sort -t/ -k1,1 -k2,2n > "$list"
    fi
    n=$(wc -l < "$list"); [ "$n" -gt 0 ] || { echo "no checkpoints for $*" >&2; exit 1; }
    scripts
    rsync -a "$list" "$HOST:wally/lists/$name.txt"; rm -f "$list"
    remote "cd ~/wally/slurm && sbatch --parsable $SBATCH_OPTS --qos=$QOS --array=1-$n%$THROTTLE --time=$TIME \
            --output=$R/logs/%x-%A_%a.out \
            --export=ALL,PC=$PC,LIST=$R/lists/$name.txt,SIF=$R/wally-sim.sif,BIN=$R/bin/$h,RES=$R/$RESDIR${CKROOT:+-ref},LIMIT=${LIMIT:-},EXTRA='${EXTRA:-}',MTIME=${MTIME:-},RAM_MIB=$RAM_MIB,QSIF=$QSIF${CKROOT:+,CKROOT=$ck} \
            array.sbatch"
    echo "$n tasks ($name), at most $THROTTLE at once"
    ;;
reference)
    # the whole region from the checkpoint of its start ($WROOT/<bench>-ref/0, prepare.sh), in whole intervals, with
    # the counters every interval; the time limit assumes 60 K instructions per second (a node ran 66 K) and adds 50 %
    shift
    for b in "$@"; do
        info=$WROOT/$b-ref/0/info.txt
        [ -f "$info" ] || { echo "no $info: run prepare.sh" >&2; exit 1; }
        I=$(awk '$1 == "interval" {print $2}' "$info"); N=$(awk '$1 == "region_instructions" {print $2}' "$info")
        l=$(( N / I * I )); h=$(( l * 3 / 2 / 60000 / 3600 + 1 ))
        echo "$b: $l instructions, time limit $h h"
        LIMIT=$l EXTRA=+HPM_PERIOD=$I TIME=$h:00:00 "$0" submit "$b-ref"
    done
    ;;
fetch)
    shift
    for b in "$@"; do
        rsync -a --include='*/' --include=wsim.log --include=uart.out --include=time.log --include=DONE --exclude='*' \
            "$HOST:wally/$RESDIR${CKROOT:+-ref}/$b/" "$WROOT/$b/"
        # checkpoints made on the cluster: only their info.txt (the weights) comes back, for summary.py
        [ -z "${CKROOT:-}" ] || rsync -a --include='*/' --include=info.txt --exclude='*' "$HOST:wally/ref/ckpt/$b/" "$WROOT/$b/"
        # and the profile's region line ("roibbv: ROI end at instruction ..., <n> in the ROI, interval ...")
        [ -z "${CKROOT:-}" ] || remote "grep -h '^roibbv: ROI end' wally/ref/prof/$b/qemu.log" > "$WROOT/$b/region.txt"
        echo "$b: $(ls "$WROOT/$b"/*/DONE 2>/dev/null | wc -l) points done"
    done
    ;;
status)
    remote 'squeue -u $USER -h -o "%.18i %.12j %.8T %.10M %R" | grep -i wally; for b in ~/wally/results/*/; do
            [ -d "$b" ] && echo "$(basename "$b"): $(ls "$b"/*/DONE 2>/dev/null | wc -l) done"; done' || true
    ;;
*)
    echo "unknown command $1" >&2; exit 1
    ;;
esac
