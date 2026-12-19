# Crashes: what a boot leaves behind

Read this when the VM crashed, restarted on its own, or a process was
killed for memory, and you are asked why.

The VM's kernel reboots at once when it panics, and the VM keeps no log
of its own, so MWT's recorder (`/mnt/mwt/bin/mwt-recorder`, started at
each boot) keeps one on the Cache disk, which a crash doesn't take:
`/cache/mwt/boots/BOOTED-ID/`, a folder a boot, named by when its kernel
started (UTC) and the start of its boot id. The newest 10 stay. A crashed
boot's folder is the newest before the current one (`cat
/proc/sys/kernel/random/boot_id` names the current one).

- `boot.txt`: which boot and which VM, and each time the recorder
  started.
- `kernel.log`: the kernel's messages from its start, with the time
  each was logged: OOM kills (`Out of memory: Killed process`), hung
  tasks, warnings.
- `samples.log`: every 5 s, `@ TIME` then the memory as the kernel counts
  it (MiB), what each memory zone has free, and the processes holding
  the most memory, with their commands. The kernel's own memory (slab,
  page tables) fits only in the `DMA32` and `Normal` zones, the RAM the VM
  booted with; the rest is `Movable`, for programs. A `total` that falls
  between samples is MWT taking RAM back for the user's machine.

A file past 4 MiB moves to `NAME.1.log`. Each write reaches the disk
before the next, so the last seconds before a crash may be missing, and a
panic's own words never reach these files: the VM's console has them, on
the user's machine.

The user's machine keeps the rest. Its activity log has an event, "The
VM stopped without MWT stopping it", with the memory MWT saw in the last
minutes: the VM's, what MWT asked it to have, and the machine's own free
RAM. Beside it are the console of the last runs (`console.log.1`, the
kernel's last words, a panic's included) and msb's output
(`bubble.log.1`). Ask the user for them when the files here don't say
why: copied to `to-vm` in the workspace (`mwt help workspace`), you read
them here.
