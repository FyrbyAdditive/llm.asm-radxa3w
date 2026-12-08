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

The paths in these scripts are the session's; they are kept as a record, not as a tool that runs from here.
