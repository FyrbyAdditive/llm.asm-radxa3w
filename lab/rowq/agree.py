#!/usr/bin/env python3
"""agree.py REF RUN: greedy replies (48 tokens) of two host builds on 32 prompts; how far they agree."""
import re, subprocess, sys
M = "/home/tim/VSCode/llm.asm-radxa3w/models/qwen3-0.6b-q8_0.asmbin"
P = """What is the capital of Australia?
Write a haiku about rain on a tin roof.
Explain what a mutex is to a ten-year-old.
List three uses for a paperclip.
Translate 'good morning, how are you?' into French and German.
Why is the sky blue? Answer briefly.
What is 144 divided by 12, and what is the square root of the result?
Summarise the plot of Romeo and Juliet in two sentences.
Give me a recipe for scrambled eggs.
What is the difference between TCP and UDP?
Write a Python function that reverses a string.
Who wrote 'Pride and Prejudice', and when was it published?
Explain photosynthesis in one paragraph.
What are the first ten prime numbers?
Describe the water cycle.
Write a limerick about a cat who loves cheese.
What does the acronym RISC stand for, and how does it differ from CISC?
If a train leaves at 3 pm travelling 60 km/h, how far has it gone by 5:30 pm?
Name the planets of the solar system in order from the sun.
What is an interrupt in a computer, and why are interrupts useful?
Write a short thank-you note to a colleague who covered my shift.
Explain the rules of chess castling.
What is the boiling point of water at sea level in Celsius, Fahrenheit and Kelvin?
Give three tips for learning a new language as an adult.
What is a linked list, and when would you use one instead of an array?
Describe how a refrigerator works.
What is the Pythagorean theorem? Give an example with numbers.
Compose a two-line poem about autumn leaves.
How many days are there in a leap year, and why do we have leap years?
What is the difference between weather and climate?
Explain what an operating system kernel does.
I have a meeting at 9, a dentist appointment at 11 and lunch with Sam at 1. Write this as a tidy schedule, then suggest when I could fit in a 45 minute run and explain why that slot is the best one given the other commitments.""".split("\n")
def gen(run, p):
    r = subprocess.run([run, M, "4", "48", "0", p], capture_output=True)
    e = r.stderr.decode()
    return re.search(r"GEN_TOKENS:([0-9,]*)", e).group(1).strip(",").split(","), len(re.search(r"PROMPT_TOKENS:([0-9,]*)", e).group(1).strip(",").split(",")), r.stdout.decode(errors="replace")
full, pre, rows = 0, [], []
for p in P:
    a, n, ta = gen(sys.argv[1], p)
    b, _, tb = gen(sys.argv[2], p)
    k = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
    same = a == b
    full += same
    pre.append(k)
    rows.append((n, k, len(a), len(b), same, p, ta, tb))
    print("%3d prompt tokens: %s" % (n, "same %d tokens" % len(a) if same else "agree for %d of %d" % (k, len(a))))
print("%d of %d replies identical; first token the same in %d; median agreement %d tokens" % (full, len(P), sum(k > 0 for k in pre), sorted(pre)[len(pre) // 2]))
import json; json.dump(rows, open("/tmp/claude-1000/s/352080694220/scratchpad/npu/agree.json", "w"), ensure_ascii=False, indent=1)
