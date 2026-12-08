# NPU lab (8 Dec 2026)

Tools for running tasks on the RK3566's NPU from a lab build of the image. Results: `docs/RADXA3W.md` on main,
"The NPU from our own code", and its log `tests/logs/2026-12-08-npu-lab.log`.

- `kernel-lab.patch`: main's `kernel.s` (commit 84824b7) with `npulab`, the routine `/bench` calls before and after
  the bench. It works through a script at `0x05F0_0000`: entries of five u64, the first the step (1 write a register,
  2 read one, 3 run a list and time it, 4 wait for a value, 5 CRC-32 of memory, 6 print words, 7 write RAM, 8 start a
  list and go on, 9 run the bench and resume after it, 10 the time).
- `gen.py`: the register list for C(M, N) = A(M, K) x B(K, N), from the traces in `runs.pkl` (`tr.py` made it from
  the Linux log of 7 Dec; `dec.py` prints a list with Mesa's register names).
- `npx.py`: lays out buffers and a script as U-Boot lines, with the CRC-32 each result should have.
- `nb2.py` ... `nb6.py`: the runs of 8 Dec, in order. `labrun.py` types a plan and runs it; `score.py` compares.
- `linux-more.sh`: the tracing run on the card's Linux that was prepared and not needed.

- `nb7.py`: the last of those runs (a second run beside the cores, resets, line spacing, burst lengths).

**The NPU in the row-scaled matmul (8 Dec 2026, evening).** `npu.s` and `npu-list.inc` at the top of this branch,
with hooks in `smp.s` (`par_rowq0`, and job bit 38 in `share`), `engine/rowq.s` (`rowq_digits` also writes the
NPU's planes; `rowq_fin` converts its sums) and `kernel.s` (`npu_init` after `model_init`, `npu_stats` after
`/bench`). Board builds only (`BOARD_RADXA3W`); the virt image and the host test driver do not contain it.

- Build: `make BOARD=radxa3w` with `--defsym RQ_MIN_N=2` (prompt batches row-scaled; 1 for decode steps too) and
  `--defsym BATCH=32` in `ASFLAGS` and, as `-Wa,-defsym,...`, in `CLANG`. `NPU_CHECK=1`: the cores compute every row
  and each NPU result is compared with theirs. `PROF=1`: times of the forward pass's other steps in the `[npu]` line.
- Fixed addresses in the low bank: list `0x3F00_0000`, vectors `0x3F10_0000`, sums `0x3F20_0000`, check copy
  `0x3F40_0000`, weights from `0x4000_0000` (420 MB).
- `nrun.py`: boot the image in the RAM stash, `/bench`, compare the reply with the host build's. `npar.py`: the
  prompts of `lens/lens.json` (25 lengths), then `/bench` for the counts.

The paths in these scripts are the session's; they are kept as a record, not as a tool that runs from here.
