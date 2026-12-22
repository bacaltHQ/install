"""Runs a command in a pseudo-terminal and answers its questions.

  python3 -I test/answer.py <log> <answers> <command> [arguments...]

<answers> is a file with one "text to wait for => answer" per line, used in
order. The answer goes in, with Return, once the text shows up after the last
one. "\\n" in an answer is a line break. The output goes to <log>. It exits with
the command's status, or with 99 when the command takes over 40 seconds or ends
before every question came up.
"""

import os
import pty
import select
import sys
import time

log_path, answers_path, command = sys.argv[1], sys.argv[2], sys.argv[3:]
with open(answers_path) as f:
    answers = [line.rstrip("\n").split(" => ", 1) for line in f if line.strip()]

pid, fd = pty.fork()
if pid == 0:
    os.execvp(command[0], command)

output, seen, deadline = "", 0, time.time() + 40
while time.time() < deadline:
    if select.select([fd], [], [], 0.2)[0]:
        try:
            data = os.read(fd, 65536)
        except OSError:
            break
        if not data:
            break
        output += data.decode("utf-8", "replace")
    if answers and answers[0][0] in output[seen:]:
        seen += output[seen:].index(answers[0][0]) + len(answers[0][0])
        # The question shows just before the script turns off echo and reads.
        time.sleep(0.3)
        os.write(fd, (answers.pop(0)[1].replace("\\n", "\n") + "\n").encode())
else:
    os.kill(pid, 9)
    output += "\n[answer.py: timed out]\n"

status = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
if answers:
    output += f"\n[answer.py: never asked: {answers[0][0]}]\n"
with open(log_path, "w") as f:
    f.write(output.replace("\r\n", "\n"))
sys.exit(99 if answers or status < 0 else status)
