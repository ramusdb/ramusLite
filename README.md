# ramusLite

**ramusLite lets you make thousands of copies of one SQLite database inside one process, instantly and almost for free.** Each copy (a *branch*) is a normal SQLite connection: you run ordinary SQL on it, and it never sees the other copies' changes. A branch stores only the pages it changed, so memory grows only with what you write.

Written in Zig, used from C today; Python is planned. Experimental.

## Why

You have one database (tens of MB to a few GB) and want many independent copies of it: one per RL episode, one per eval run, one per search step. Copying the file every time is slow and eats memory or disk. With ramusLite a copy costs a pointer, and a copy that writes 10 rows pays for about 10 pages.

## How it works

```mermaid
flowchart LR
    base[("base.db<br/>read-only, on disk")]
    base --> A["branch A<br/>changed pages only"]
    base --> B["branch B<br/>changed pages only"]
    B --> C["fork of B<br/>shares B's pages"]
```

- The base `.db` file is opened **read-only** and is never written.
- A **branch** = the base + a tree of the pages it changed.
- A **fork** of a branch copies nothing: both sides share the tree, and a write copies only the path it touches.
- Each branch is a regular `sqlite3*` connection on the `ramus` VFS. SQL, indexes, transactions: all stock SQLite (3.54.1, built into the library).

## Build

You need Zig **0.17.1** exactly (the build refuses any other version).

```sh
zig build lib     # zig-out/lib/libramus.a + zig-out/include/{ramus,sqlite3}.h
zig build test    # fast test suite (~2 min)
```

Link your program with `libramus.a`. It already contains SQLite: do not link a second SQLite.

## Example (Python, planned)

> **Not built yet.** There are no Python bindings today; this is the shape they are meant to have. What works now is the C API below.

```python
import ramus

db = ramus.open("data.db")              # read-only base
base = db.snapshot()

a = base.branch()                       # branch A: instant
con = a.connect()                       # a normal SQLite connection
con.execute("DELETE FROM users WHERE id > 100")

b = a.fork()                            # B = copy of A: instant
b.connect().execute("UPDATE users SET name = 'x'")
# A does not see B's update; data.db is untouched.

b.snapshot().flatten("copy.db")         # any snapshot -> a regular .db file
```

One branch per RL episode:

```python
for episode in range(1000):
    with base.branch() as br:           # instant; dropped at the end of the block
        run_agent(br.connect())         # the agent may write anything
```

### Threads, the GIL and `fork()`

- **Threads:** give each thread its own branch (a branch connection belongs to the thread that opened it). Snapshots can be read from any thread.
- **The GIL:** if your Python code holds the GIL most of the time, threads do not run in parallel. Then use processes, or the server below.
- **Processes:** a child process cannot use the ramus objects it inherited through `os.fork()` (they return `RAMUS_MISUSE`). It must call `ramus.open` itself; then it works, in any start method of `multiprocessing` (`spawn`, `forkserver` or `fork`). Branches cannot move between processes: each process makes its own.

### Server (prototype idea, planned)

When you need many Python processes and the GIL gets in the way: one server process keeps the base and all the branches, and the workers talk to it over a socket. The branches never leave the server, so the "no moving between processes" rule does not matter.

```sh
ramus serve data.db --port 7000         # holds the base and every branch
```

```python
from ramus.client import Client

c = Client("127.0.0.1:7000")            # in any worker process
a = c.branch()                          # a branch on the server
a.execute("DELETE FROM users WHERE id > 100")
b = a.fork()                            # instant, on the server
rows = b.query("SELECT count(*) FROM users")
a.close(); b.close()
```

## Example (C, works today)

```c
#include "ramus.h"

ramus_db *db;
ramus_snapshot *base;
ramus_branch *a, *b;
sqlite3 *ca, *cb;

ramus_db_open("data.db", NULL, &db);        /* read-only base */
ramus_db_snapshot(db, &base);

ramus_snapshot_branch(base, NULL, &a);      /* branch A: instant */
ramus_branch_open(a, NULL, &ca);            /* a normal sqlite3* */
sqlite3_exec(ca, "DELETE FROM users WHERE id > 100", 0, 0, 0);

ramus_branch_fork(a, NULL, &b);             /* B = copy of A: instant */
ramus_branch_open(b, NULL, &cb);
sqlite3_exec(cb, "UPDATE users SET name = 'x'", 0, 0, 0);
/* A does not see B's update; data.db is untouched. */

sqlite3_close(cb); ramus_branch_close(b);
sqlite3_close(ca); ramus_branch_close(a);
ramus_snapshot_release(base);
ramus_db_close(db);
```

Every call returns `RAMUS_OK` (0) or an error code; check them in real code. `ramus_errmsg()` explains the last failure.

## What you get

- **Fork** a branch in O(1) (`ramus_branch_fork`), or freeze it into an immutable **snapshot** (`ramus_branch_snapshot`) that many threads can read.
- **Diff** two snapshots: which pages changed (`ramus_diff`) and which tables/indexes they belong to (`ramus_diff_tables`).
- **Flatten** any snapshot into a regular `.db` file (`ramus_flatten`).
- **Memory limit** per branch: a write past the limit fails with `SQLITE_FULL` and rolls back; the process keeps running.
- **Stats**: memory per branch and in total (`ramus_branch_stats`, `ramus_db_stats`).

## Rules (read before using)

- **Nobody may write the base file** while it is open. Make it read-only: `chmod 444 data.db`.
- The base must not be in WAL mode (convert it first: `PRAGMA journal_mode=DELETE`).
- **One connection per branch**, used by one thread at a time. Snapshots can be read from any number of threads.
- Fork or snapshot a branch **only between write transactions** (inside one you get `RAMUS_BUSY`).
- Branches live only in the process that made them. After `fork()` the child cannot use them; `ramus_flatten` is the only way to move data out.
- The branch connection always runs with `journal_mode=MEMORY` and `locking_mode=EXCLUSIVE`; trying to change them (or `page_size`) is refused.
- No WAL, no mmap, no merge of branches.

The full contract (threads, out-of-memory, limits) is in the comments of [`include/ramus.h`](include/ramus.h).

## Status

Works and is tested (page table, VFS, C API, forks, diff, memory limit, threads, out-of-memory, multi-process). Not yet done: the end-to-end benchmark against file copies, `clonefile` and in-memory SQLite, anything on Linux, the Python bindings and the server.

## More

- [`include/ramus.h`](include/ramus.h): the C API and its exact rules.
- [`docs/pagetable.md`](docs/pagetable.md): how the page tree works.
- [`bench/results/README.md`](bench/results/README.md): benchmarks so far.
- [`LIMITATIONS.md`](LIMITATIONS.md): known limitations, bugs and assumptions.
