# NAS-2026 | MergerFS and SnapRAID

###### guide-by-example

![overview](https://i.imgur.com/xANsRO7.png)

A **NAS** that:

  * Allows **mixing** HDDs of various sizes.
  * Easy to **add** more storage at any time.
  * A **parity drive** that protects against disk failure.
  * Free and **open source**.

But:
  
  * It's **more work** than just installing
    [TrueNAS](https://www.truenas.com/)
    or [OMV](https://www.openmediavault.org/).
  * Requires a solid **knowledge** of linux and the terminal.
  * SnapRAID **isn't realtime**.<br>
    Can only recover data to the state of the last `snapraid sync`,
    which usually runs every 24h.
  * Bad for **frequently changed** data, or millions of small files.<br>
    But that means ideal for media servers - movies, shows, music, photos, audiobooks,...

*A notice*<br>
Not yet running this setup with actual data.
This guide is a way to prepare and document for the deployment.
Also AI - chatgpt and claude were used for scripts and sanity checks.
But no blind trust, stuff was investigated, checked against documentation
and thoroughly tested.

### Chapters:

* [Preparation](#Preparation) - Linux and disk setup
* [MergerFS](#MergerFS) - Merge many disks into one mount point
* [SnapRAID](#SnapRAID) - Protection against disk failure with notifications
* [Network File Sharing](#Network-File-Sharing---Samba-and-NFS) - Samba and NFS
* [HDD Spindown](#HDD-Spindown) - Saving power, extending drive life 
* [Hardware](#Hardware) - Options and recommendations

# Preparation

![linux-distros](https://i.imgur.com/fUUP3VA.png)

Have a Linux installed.<br>
I use Arch, installing it using [archinstall](https://wiki.archlinux.org/title/Archinstall),
and have [ansible playbooks](https://github.com/DoTheEvo/ansible-arch)
to set it up how I like it.

Format and partition disks and mount them using fstab.

* Create a new partition **table** on each disk.<br>
  `sudo parted /dev/sdb --script mklabel gpt`<br>
  `sudo parted /dev/sdc --script mklabel gpt`<br>
  `sudo parted /dev/sdd --script mklabel gpt`<br>
  `sudo parted /dev/sde --script mklabel gpt`<br>
* **Partition** disks.<br>
  `sudo parted /dev/sdb --script mkpart primary ext4 0% 100%`<br>
  `sudo parted /dev/sdc --script mkpart primary ext4 0% 100%`<br>
  `sudo parted /dev/sdd --script mkpart primary ext4 0% 100%`<br>
  `sudo parted /dev/sde --script mkpart primary ext4 0% 100%`<br>
* **Format** the partitions and label them.<br>
  `sudo mkfs.ext4 -m 0 /dev/sdb1 -L disk_1`<br>
  `sudo mkfs.ext4 -m 0 /dev/sdc1 -L disk_2`<br>
  `sudo mkfs.ext4 -m 0 /dev/sdd1 -L disk_3`<br>
  `sudo mkfs.ext4 -m 0 -T largefile4 /dev/sde1 -L parity`<br>
* Create **directories** where drives will be mounted.<br>
  `sudo mkdir -p /mnt/disk_{1..3} /mnt/parity /mnt/pool`
* Make these directories **immutable**, preventing writes on to the system drive
  in case of a mount failure<br>
  `sudo chattr +i /mnt/disk_{1..3} /mnt/parity /mnt/pool`<br>
  To check if the flag is there:<br>
  `sudo sh -c 'd=$(mktemp -d); mount --bind / "$d"; lsattr -d "$d"/mnt/* | sed "s|$d||"; umount "$d"; rmdir "$d"'`

* Edit **fstab** to mount drives at boot.<br>
  ![fstab-pic](https://i.imgur.com/mj8aPUB.png)
  To make things easier, here’s **a script that generates the fstab entries**.<br>
  It expects ext4, it includes disk sizes and serial numbers,
  as well as a commented out mergerfs section that can be used later.
  <details>
  <summary><h5>disks-fstab-entries.sh</h5></summary>

  ```bash
  #!/bin/bash
  echo "# ======================================================"
  echo "# MERGERFS and SNAPRAID DISKS"
  echo "# ======================================================"
  echo

  lsblk -P -o NAME,UUID,FSTYPE,SIZE,PKNAME,LABEL | while IFS= read -r line; do
      eval "$line"

      [[ -n "$PKNAME" ]] || continue
      [[ -z "$UUID" || "$FSTYPE" =~ ^(swap|zram|iso9660)$ ]] && continue

      serial=$(lsblk -dn -o SERIAL "/dev/$PKNAME" 2>/dev/null)
      label=$(printf '%b' "${LABEL:-no-label}")   # turn \x20 etc. back into characters
      mnt=${label// /\\040}                       # fstab wants \040 for a space
      echo "# $NAME ($SIZE, label: $label, SN: ${serial:-unknown})"
      echo "UUID=$UUID /mnt/$mnt $FSTYPE defaults,nofail,errors=remount-ro 0 2"
      echo
  done

  echo "# ======================================================"
  echo "# MergerFS pool combining the disks"
  echo "# ======================================================"
  echo
  echo "# /mnt/disk_* /mnt/pool fuse.mergerfs defaults,nofail,category.create=pfrd,func.getattr=newest,fsname=mergerfs 0 0"
  ```

  </details>

  * Create `~/disks-fstab-entries.sh` and paste the code
  * Make the script executable: `chmod +x disks-fstab-entries.sh`
  * Run it: `~/disks-fstab-entries.sh`<br>
    It echoes stuff into the terminal for you to copy/paste into fstab.
  * Remove the lines you don't need, **edit the mount points** as needed,
    since they are taken from labels

To mount all disks defined in fstab - `sudo mount -a` or just reboot.<br>
Check if all is fine with `lsblk` and `lsblk -f` and `duf` or `dysk`.



# MergerFS

![duf-pic](https://i.imgur.com/HRD6Al1.png)

* [Github](https://github.com/trapexit/mergerfs)
* [The documentation.](https://trapexit.github.io/mergerfs/)

Merges disks of various sizes in to **one combined pool**.

* When writing to that pool, files are **spread** across the disks
* Works at the **file level**, as opposed to block level.<br>
  Means files are **plainly accessible**, even if any of the disks
  would be pulled out and placed in another machine,
  the filesystem and the files are just there.
* Think of it as a **virtual mount point**, not a typical filesystem.
* There is **NO redundancy, NO protection.** MergerFS is all about just
  merging disk space.<br>
  That's why we use SnapRAID later.
* Very **simple setup** and configuration with a single line in `/etc/fstab`
* **Easy to add drives**, even ones already containing data. No rebuild time.
* **Good performance**, near native, with just fuse overhead, low cpu/ram usage.
* Written in C and C++.

### MergerFS setup

* **Install** mergerfs.
* Create a directory for the **final mount point**.<br>
  `sudo mkdir /mnt/pool`<br>
* Make that directory **immutable**, preventing writes if nothing is mounted.<br>
  Do not run this command if something is mounted there.<br>
  `sudo chattr +i /mnt/pool`<br>
  To check if the flag is there:<br>
  `sudo sh -c 'd=$(mktemp -d); mount --bind / "$d"; lsattr -d "$d"/mnt/* | sed "s|$d||"; umount "$d"; rmdir "$d"'`
* **edit the fstab**, add mergerfs mount definition.<br>
  ```
  /mnt/disk_* /mnt/pool fuse.mergerfs defaults,nofail,category.create=pfrd,func.getattr=newest,fsname=mergerfs 0 0
  ```
  <details>
  <summary><i>The fstab definition options explained</i></summary>

  * `/mnt/disk_*` - is a wildcard that catches all desired disks mounts.<br>
    Could also be explicitly written *"/mnt/disk_1:/mnt/disk_2:/mnt/disk_3"*
  * `/mnt/pool` - where to mount the final combined disk space
  * `fuse.mergerfs` - defines it as a mergerfs fuse union "filesystem"
  * `defaults` - bunch of default fstab mount options
  * `category.create=pfrd` - sets create policy to a random distribution,
    but the available free space affects the odds.
  * `func.getattr=newest` - since the same folder can exist on several disks
    this func makes stat checks all branches and reports the newest modification
    time of a directory, so media servers spot new files
  * `fsname=mergerfs` - just defines what name to show in info/disk utilities
  * `0 0` - the first zero is some legacy backup dump, and second is about fsck
    at boot. Since mergerfs is union filesystem no fsck for it.

  Looking around the internet there are other mount options being used,
  but digging deeper shown that some were
  [deprecated](https://trapexit.github.io/mergerfs/latest/config/deprecated_options/)
  or were made in to defaults, or were not ideal to pick in the first place.<br>
  Of note is that there is no [caching](https://trapexit.github.io/mergerfs/latest/config/cache/)
  in this setup.

  </details>
* Make sure **mergerfs mounts only after all other drives** are mounted:
  * `sudo systemctl daemon-reload` - reloads info from fstab
  * `sudo systemctl edit mnt-pool.mount` - creates an override file
  * ```
    [Unit]
    RequiresMountsFor=/mnt/disk_1 /mnt/disk_2 /mnt/disk_3
    ```
* Mount it, or reboot.<br>
  `sudo mount /mnt/pool`
* **Take ownership** of the new mount `sudo chown -R $USER:$USER /mnt/pool`
* **Done**.

<details>
<summary><h3>MergerFS policies details</h3></summary>

* [The official docs](https://trapexit.github.io/mergerfs/latest/config/functions_categories_policies/)

A major aspect of mergerfs is picking the policy that decides **how the data
are spread** across the drives. 
Reading the official documentation is a **must do** if planning to move away
from the defaults... but to give some quick idea.

Two types

  * **Path Preserving** - The top directory anchors everything to a specific
    drive. Side effect is that if a disk gets full the new write in to
    that directory fails. You can also use one of the less strict
    path preserving polices, the ones starting with `msp...` that will
    start putting stuff to another drive instead of failing.
  * **Not Path Preserving** - Data go to a disk with the most free space,
    or with the least used space, or the disk is picked randomly,
    or some variation. The directories structure plays no role.

The **default** policy is `pfrd` which picks disk randomly,
but the available free space affects the odds.

#### Possibility to mix policies

MergerFS offers fine control and one can have different policy
for directories and for files. 

```
/mnt/disk_* /mnt/pool fuse.mergerfs defaults,nofail,func.create=msppfrd,func.mkdir=pfrd,func.getattr=newest,fsname=mergerfs 0 0
```

* `func.create=msppfrd` - path preserving for files
* `func.mkdir=pfrd` - directories are spread randomly

Kinda like the idea of having stuff grouped by a directory, but not all the way
to the top. Meaning that files that are together in the same directory
end up on the same disk, but directories themselves are spread around.<br>
Feels like this makes the best use of the aspect of mergerfs where you
get to keep the data on surviving drives after a failure.<br>
But it kinda depends on the type of data you have.

  * Shows, music, audiobooks,... benefit from this approach as just
    having some of the files of a season, or audiobook or an album is the same
    as not having it at all.
  * Photos, documents,.. here this approach might be worse, as a disk failure
    loses you entire year of photos or an entire vacation because photos were
    in a directory titled *"2019"* and *"Vacation Iceland"*. Which might
    be worse than having at least some of them because they were
    spread across drives.

btw, using this I noticed that only the very last subdirectory in a tree 
has its files together on one disk.
If a directory has subdirectories but also has files inside it,
those files get spread between disks as directory path exists on several disks...

</details>

<details>
<summary><h3>Adding a new drive </h3></summary>

Run through the [Preparation](#Preparation) chapter again,
but only for the new disk.<br>

* Partition it, label it, create folder for its mount point `/mnt/disk_X`,
  make it immutable
* Edit the fstab.
  * Add disk_X along the other disks so it mounts on boot.
  * Mergerfs uses a wild card `/mnt/disk_*`,
    so the new disk will be included in the pool automatically.
* add the disk to the override list `sudo systemctl edit mnt-pool.mount`
* reboot the system for clean new mount of all the drives.
  

For snapraid, if the size of the new drive is smaller or equal
to the current parity drive... just add it to the snapraid config
as an another data drive.

* edit `/etc/snapraid.conf`
* add `disk_X` in the data disks section 
* execute `sudo snapraid sync` or let it run automatically at the next schedule

If the drive is larger...<br>
either accept you are not protecting it, or it's your new parity drive.
which just means same stuff as before with partitioning, mounting, labeling,
fstab,.. and then parity settings in `/etc/snapraid.conf`.<br>
And after that it's full parity rebuild with `sudo snapraid sync`.

</details>

# SnapRAID

![snapraid](https://i.imgur.com/KW8uGjY.png)

* [Github](https://github.com/amadvance/snapraid)
* [Changelog](https://github.com/amadvance/snapraid/blob/master/HISTORY)
* [The documentation.](https://www.snapraid.it/manual)
* [Arch Wiki](https://wiki.archlinux.org/title/SnapRAID)

Provides parity **protection against disk failure** and bitrot.<br> 
The parity disk must be larger or equal in size to the largest of the data
drives it protects, but that one parity drive can protect whatever number of
data drives. Adding more parity drives guards against multiple disks
failing at once.<br>
Unlike regular raid that is ever going,
snapraid **needs a scheduled periodic sync**, usually once every 24 hours.
We can return only to the state when the last sync was run.
Also if the data on the the other drives were modified/deleted after the sync,
then that change can prevent full recovery as against those data parity
is calculated.
This behavior makes it good only for data that do not change often,
like movies, shows, music, photos, audiobooks, videos,...<br>
Of note is also that snapraid is saving parity
information in to a single file - `snapraid.parity`<br>
Written in C.

*A note*<br>
Backups are better than parity protection typical for raid setup,
or this snapraid stuff. Be sure you understand the difference,
pros and cons, understand why people say *"raid is not a backup"*

### SnapRAID setup

* install snapraid.
* Create `/etc/snapraid.conf`
  ```bash
  # Parity file on a dedicated parity disk
  parity /mnt/parity/snapraid.parity

  # Data disks, the order matters!
  data disk_1 /mnt/disk_1
  data disk_2 /mnt/disk_2
  data disk_3 /mnt/disk_3

  # Content file with metadata for recovery
  content /var/lib/snapraid.content
  content /mnt/parity/snapraid.content

  # Excludes
  exclude /lost+found/
  exclude .Trash-*/
  exclude .recycle/

  # autosave every 50GB
  autosave 50
  ```
* `sudo snapraid sync` - the first initial sync

### SnapRAID automation and notifications

![ntfy](https://i.imgur.com/KZZmv7d.png)

A script that runs daily that checks if disks are mounted, executes sync,
scrub, and periodic smartctl disks health checks and health tests and sends
[ntfy](https://github.com/DoTheEvo/selfhosted-apps-docker/tree/master/gotify-ntfy-signal)
push notifications.

Of note is that if it detects 100 files missing since the last sync,
it will pause sync for 7 days to allow for recovery if the vanished files
were not intentional. Number of days and files are set in the configuration section.

Check the script itself, the config section at the top for more details.

* **Make sure** all the utilities used by the script are present<br>
  `which snapraid smartctl curl flock`
* create a file `/opt/snapraid-sync-and-maintenance.sh`<br>

* [snapraid-sync-and-maintenance.sh](./snapraid-sync-and-maintenance.sh)  

* Make it executable `sudo chmod +x /opt/snapraid-sync-and-maintenance.sh`
* create a systemd unit and a timer files.

  `/etc/systemd/system/snapraid-sync-and-maintenance.service`
  ```bash
  [Unit]
  Description=SnapRAID sync, scrub, smartctl check, smartctl tests

  [Service]
  Type=oneshot
  ExecStart=/opt/snapraid-sync-and-maintenance.sh
  ```

  `/etc/systemd/system/snapraid-sync-and-maintenance.timer`
  ```bash
  [Unit]
  Description=SnapRAID sync, scrub, smartctl check, smartctl tests

  [Timer]
  OnCalendar=*-*-* 00:19:00
  Persistent=true

  [Install]
  WantedBy=timers.target
  ```
* enable the timer<br>
  `sudo systemctl enable --now snapraid-sync-and-maintenance.timer`

Useful commands:

* `systemctl list-timers`
* `journalctl -u snapraid-sync-and-maintenance.service`


<details>
<summary><h3>SnapRAID recovery procedure</h3></summary>

![snapraid-diff](https://i.imgur.com/OaFLVdp.png)

If one of the disks fails, **do not run** plain command `snapraid sync`
or snapraid might think the files that are gone were deleted on purpose!
It [should complain](https://i.imgur.com/RoIsw9H.png)
and require `-E, --force-empty` flag for sync to happen when an entire
data disk that previously had files is now empty, but still...

**Simulating a disk failure.**

* before recovery/testing disable the scheduled sync service timer so
  that it does not suddenly start in the middle<br>
  `sudo systemctl disable --now snapraid-sync-and-maintenance.timer`
* umount one of the disks `sudo umount /mnt/disk_2`
* manually execute scheduled snapraid-sync-and-maintenance script<br>
  `sudo systemctl start snapraid-sync-and-maintenance.service`
* a notification should come that something is fucky,
  assuming you have notifications setup
* ssh in and `lsblk` and `sudo snapraid diff`,<br>
  maybe check the last run in the journal `systemctl status snapraid-sync-and-maintenance.service`
* check network share and see missing episodes in shows or other files
* simulate replacing the dead drive by wiping it clean
  * `sudo wipefs -a /dev/sdc`
  * `sudo parted /dev/sdc --script mklabel gpt`
  * `sudo parted /dev/sdc --script mkpart primary ext4 0% 100%`
  * `sudo mkfs.ext4 -m 0 /dev/sdc1 -L disk_2`
  * `sudo mount /dev/sdc1 /mnt/disk_2`
  * do `lsblk -f` and edit the fstab with the new uuid so it gets mounted on boot
  * reload for fstab changes `sudo systemctl daemon-reload`
* run **snapraid recovery** `sudo snapraid fix -d disk_2`
* verify the recovered files `sudo snapraid -d disk_2 -a check`
* afterwards check snapraid status and browse if stuff is really back in place
* fix the ownership and permissions for files and directories
  * `sudo chown -R $USER:$USER /mnt/disk_2`
  * `sudo find /mnt/disk_2 -type d -exec chmod 755 {} \;`
  * `sudo find /mnt/disk_2 -type f -exec chmod 664 {} \;`
* re-enable the scheduled sync service timer that we stopped<br>
  `sudo systemctl enable --now snapraid-sync-and-maintenance.timer`
* done

Test if stuff in shares is as it should be.

</details>

<details>
<summary><h1>Network File Sharing - Samba and NFS</h1></summary>

![samba-nfs](https://i.imgur.com/DzpdluV.jpeg)

[Official docs on remote filesystems](https://trapexit.github.io/mergerfs/latest/remote_filesystems/)

* **Samba** - Well supported by all systems - windows, linux, android, macos,...<br>
  also called by the protocol name - SMB or CIFS
* **NFS** - Simple, ideal for sharing files between linux machine.
* **iSCSI** - Sharing network storage as a block device, literally appears
  as an unformatted disk on a client machine. Good support, great performance
  and can be very useful, but impossible to do with file based MergerFS approach.

<details>
<summary><h2>Samba Setup</h2></summary>

![samba](https://i.imgur.com/8WkDmsA.png)

[Arch Wiki](https://wiki.archlinux.org/title/Samba)

* Install samba.
* Copy the config below in to `/etc/samba/smb.conf`<br>
  notice the user named `bastard` being used in it, replace with yours.<br>
  The config needs to exist or other commands wont work.
* Add your local linux user to samba and set password.<br>
  `sudo smbpasswd -a bastard`<br>
  Messier alternative, create a new user just for samba
  * `sudo useradd -M -s "$(which nologin)" smbuser`
  * that user either needs ownership of the shared folder
    `sudo chown -R smbuser:smbuser /mnt/pool`, or needs to be added to the group
    of whoever owns it `sudo usermod -aG myspeciallocaluser smbuser`
    and make sure permission allows group to write `sudo chmod 0775 /mnt/pool`
* enable smb.service - `sudo systemctl enable --now smb.service`
* I don't install `nmb.service` for the old netbios discovery, it's a dead technology.
* If windows machines should have the PC appear in network on it's own, 
  install **wsdd** and enable  the service `sudo systemctl enable --now wsdd.service`

`/etc/samba/smb.conf`
```
[global]
   # Security
   security = user
   map to guest = Never
   server min protocol = SMB2

   # Network
   disable netbios = yes
   smb ports = 445
   dns proxy = no
   deadtime = 0

   # MergerFS/FUSE compatibility
   aio read size = 0
   aio write size = 0
   kernel oplocks = no
   posix locking = no
   strict locking = no
   use sendfile = yes
   #use sendfile = no          if transfer issues 
   min receivefile size = 16384
   #min receivefile size = 0   if transfer issues

   # Performance
   socket options = TCP_NODELAY

   # Logging
   log file = /var/log/samba/%m.log
   max log size = 1000

   # Disable printing
   load printers = no

[Pool]
   path = /mnt/pool
   browseable = yes
   writable = yes
   guest ok = no
   valid users = bastard
   create mask = 0664
   directory mask = 0775
   force user = bastard
   force group = bastard

```

#### Permanent Samba mount at boot

* [Instructions here.](https://github.com/DoTheEvo/selfhosted-apps-docker/blob/master/_knowledge-base/mounting_network_share_linux.md)

---
---

</details>

<details>
<summary><h2>NFS Setup</h2></summary>

![nfs](https://i.imgur.com/904rDGH.png)

[Arch Wiki](https://wiki.archlinux.org/title/NFS)

**Ideal** for sharing between **linux machines**, hypervisor,
and also works ok in the apple ecosystem.
Windows has some support, but samba is more reliable for regular use.<br>
**NFS v3** is picked, as oppose to v4, for simplicity, robustness, and performance.<br>
With v3 the access control to shares is only **IP based**,
allowing in specific IPs, or entire networks.


* edit fstab and add to mergerfs line: `never-forget-nodes=true,inodecalc=path-hash,`
  as mergerfs docs recommend. Reboot.<br>
* install nfs<br>
  on arch it's `nfs-utils`
  * reboot if you did system updates or what not 
* edit `/etc/nfs.conf` and enable nfs version 3<br>
  ```
  [nfsd]
  vers3 = y
  vers4 = n
  ```
* edit `/etc/exports` adding line that sets up a share<br>
  `/mnt/pool 10.0.19.0/24(rw,no_root_squash,fsid=1)`<br>
  <details>
  <summary><i>nfs export options explained</i></summary>
  
  * `rw` - read and **write** allowed
  * `no_root_squash` - if mounted at linux that requires to write
    to the share as root, its respected and the files are owned by root, uid 0
  * `fsid=1` - manually set filesystem id, with mergerfs it might be useful
    to have stability
  * `async` - is now default so skipped, better performance on write,
    but on power loss or crashes data might be lost
  * `no_subtree_check` - is now default so skipped, improves reliability
    and performance at the expense of some potential security issues
  * `all_squash` - anyone and everyone who writes, that write is squashed 
    to be done by the anonymous user with specific uid/guid
  * `anonuid=1000,anongid=1000` - defines uid/guid of the anonymous user

  </details>

* enable nfs-server service - `sudo systemctl enable --now nfs-server`
* for file permissions:
  * on the server have your user have ownership of the share
    `sudo chown -R $USER:$USER /mnt/pool`
  * command `id` tells uid/gid of that user of yours.<br>
    if the client side user has the same uid/gid stuff will just work
  
 For more users from one machine the easiest way is to use `all_squash` 
 which makes the server treat every request as one user, so uids, groups, umask,...
 don't matter.
 * `/mnt/pool 10.0.19.0/24(rw,all_squash,anonuid=1000,anongid=1000,fsid=1)`

 **Quirk:** Double Commander tries to copy ownership and complains.
Untick "copy ownership" in its copy dialog.


#### Permanent NFS mount at boot

* [Instructions here.](https://github.com/DoTheEvo/selfhosted-apps-docker/blob/master/_knowledge-base/mounting_network_share_linux.md)

---
---

</details>

</details>

---
---


<details>
<summary><h1>HDD Spindown</h1></summary>

![spindown-gif](https://i.imgur.com/QrhQWQc.gif)

Saves \~3W of power per disk, heat, vibrations, wear, noise,...
but the first time accessing the storage takes \~5 seconds.

**Disks might or might not spindown on their own on idle without you
doing anything.**<br>
Most distros don't force it, but the firmware preset of the disks might.

* command showing the spindown state of every drive:<br>
  `for d in /dev/sd[a-z]; do echo -n "$d: "; sudo hdparm -C "$d" | grep state; done`

[Hdparm](https://linux.die.net/man/8/hdparm) can change power saving and
idle time, but from my testing it was not reliable, maybe HBA issue...
[Previous versions](https://github.com/DoTheEvo/NAS-MergerFS-SnapRAID/tree/634afd9ebc273a9cf613cc34974c4318019d0b26)
of this guide used it to set hdparm -B and hdparm -S,
but now rather a dedicated utility and a systemd service are used for spindown
on idle. Though could also be just a short script...

### Control spindown 

* install [hd-idle-go](https://github.com/adelolmo/hd-idle)<br>
  Arch has it on AUR
* edit `/etc/default/hd-idle`, 7200 is 2 hours idle before spindown
  ```bash
  START_HD_IDLE=true
  HD_IDLE_OPTS="-c ata -i 7200 -a sda -i 0 -l /var/log/hd-idle.log"
  # -c ata        send ATA standby - works behind the HBA
  # -i 7200       spin down any disk after 7200 seconds idle
  # -a sda -i 0   sets exception for the OS drive sda
  # -l /var/log/hd-idle.log logging in to a file
  ```
* Enable the service<br>
  `sudo systemctl enable --now hd-idle.service`
* check the service `systemctl status hd-idle.service`<br>

---

Be aware, freshly formated ext4 disks finish their initialization
in the background. Kernel runs `ext4lazyinit` process that zeros inodes
and disks can be heard chirping and doing something even when there should be
no activity. Also disks firmware might be doing stuff on its own occasionally.

### Monitoring spindowns and spinups

hd-idle has its own log file `/var/log/hd-idle.log`<br>
to get nice per day total spinups theres a command:
```
sudo awk '{gsub(",",""); n[$2" "$6]++; s[$2" "$6]+=$10}
  END{for(k in n) printf "%s spinups=%d standby_h=%.1f\n", k, n[k], s[k]/3600}' /var/log/hd-idle.log | sort
```

</details>

---
---

<details>
<summary><h1>Hardware</h1></summary>

![pic-nas-cases](https://i.imgur.com/dnUzBYJ.jpeg)

### Case

Should be the very first thing you decide on.<br>
How big or small, how expensive, how many 3.5"/2.5" disks positions?
What motherboard and PSU will fit in it?<br>
My pick - mATX case from aliexpress - [Sagittarius](https://youtu.be/fjqKEmNot_M)
  
  * was 150€ with shipping
  * I like the idea of a smaller case, but not too small as ITX motherboards are expensive
    and much more limiting with PCIE slots.
    SFX power supplies got much more expensive too.
  * 8x 3.5" hot swappable disk bays, sata / sas compatible
  * great cooling with space for 2x 120fans just for disks,
    and another 2x 120 for the mobo section

Other popular cases

  * Jonsbo N line has nice stuff
  * Fractal design is often picked, with node line for smaller cases,
    and Define R5 R6 when big case is not an issues and you want lot of positions.
  * [InWin Chopin MAX](https://i.imgur.com/YLXIS21.png) - when 3.5" disks are
    not needed, just want a tiny case.

---

![hba-cards-pic](https://i.imgur.com/BtcqZSB.jpeg)

### HBA card

If you have more than 4x disks, it might be difficult finding a motherboard
with enough sata ports.
Or if you plan to to run TrueNAS in a VM you need an HBA card that you
passthrough in to it, so that TrueNAS has full access to disks
without any abstraction layers.

The ideal solution is to buy a used enterprise-tier raid card
in the IT mode.<br>
The IT mode means the raid functionality is disabled and it's just
a pcie card that provides you with plenty of sata connection for the drives.
But it is of high quality as you don't want to be trying
to solve - *why sometimes some disks are disconnecting or speeds are weird*,
or whatever issues...<br>
These cards cost like 400€ new, but you can get them cheap on ebay.

General cards overview - [youtube video](https://youtu.be/hTbKzQZk21w)

**The Naming Scheme**

* LSI - the company that manufactures the chips, owned by Broadcom
* SAS2008; SAS3008; SAS3408; SAS3808 - specific chip
* 9211-8i; 9300-8i; 9400-8i; 9500-8i - specific model of a card,
  usually with x8 disks connections
* Various cable connector types - SFF-8087; SFF-8643; SFF-8654;...

9211-8i used to be the go-to recommendation since they are cheap
and the performance is more than enough for spinning drives.<br>
Then the price of 9300-8i started to drop and is about 40€,
So why not get newer hardware...

But then theres the power consumption.<br>
[A video](https://www.youtube.com/watch?v=tQOI2pUUVDE)
came out measuring power consumption of these, and the 9300 was idling
at highest 11W, the newer and more expensive 9400 was 7W and 9500 was 6W.
The old 9211 was 7W. So take that in to consideration.

And to repeat, it must be in the IT mode and ideally ordered straight away
with cables. There are sellers with 99%+ positive feedback with 150k+ items
sold, so one should not be too scared of buying these.

---

![cpus-mobo-pic](https://i.imgur.com/Y7CGiFF.jpeg)

### CPU, motherboard, ram

Can be anything you have on hand, can be something really special,
all depending on needs, wants and the budget.

Big decision Intel vs AMD.

* Intel - bit [better igpu performance](https://github.com/DoTheEvo/selfhosted-apps-docker/tree/master/jellyfin#testing-various-hardware)
  for video transcoding, if planing to run something like jellyfin...
* AMD - possibility to go ECC ram with some CPUs, which improves stability
  and reliability a bit

You can also go budget option with something like N100 based motherboard,
like [ASRock N100M](https://www.asrock.com/mb/Intel/N100M/),
but not having 2.5gbit network card is kinda deal breaker for me.

Currently in my NAS I have an old pentium G3240, waiting for me to decide what
I like to to put in... and then the ram prices happened...

---

![psu-pic](https://i.imgur.com/8Aiosug.jpeg)

### Power supply

[PSU tier list](https://www.reddit.com/r/pcmasterrace/comments/1iry3a3/new_and_updated_psu_tier_list_is_out/)

My go-to used to be seasonic, but they started to get really expensive
with the PSUs actually manufactured by them.

Last few years I went with ADATA XPG core reactor II (not the VE version).
It's manufactured by CWT, has A+ rating on the tier list, 10 years warranty
and costs me 80€.<br> 
Switching from a very old seasonic that my test NAS had,
power consumption went from 26W idle to 22W idle.
Fucking stiff cables though.

---

![network-stuff-pic](https://i.imgur.com/gQ8hIrH.jpeg)

### Network cards

Plan ahead, higher speed NICs require also higher speed switches.

**2.5gbit**

Started to be really affordable. There are switches from ubiquiti and mikrotik
and 2.5gbit NICs are really common in new motherboards now.
So it's not that expensive and usually worth it, as even a single spinning HDD
is 2x faster than the pathetic 1gbit network speed.

**10gbit**

People like the idea and the cost of getting there is doable,
but if in the planning stage and your home situation allows it...
plan **not to** go for 10GBase-T, meaning **not going rj45** copper twisted pair
cables and buying 10gbit rj45 switches and NICs. They tend to run very hot,
with high power consumption. But I understand, if you already have cat6a
cable run... it's bothersome to start to think about cables again.

But if your situation allows, **consider going for SFP+** switches and NICs.<br>
For distances under 7m you use cheap and very reliable DAC cables.
For longer runs its optical with transceivers.<br>
SFP+ switches run cool enough to be passively cooled.
Popular cheap choices are Mikrotik CRS305-1G-4S+IN and CRS309-1G-8S+.
But many of their switches have few SFP+ ports.<br>
For 10gbit network cards popular choice is used ebay - intel x520s or x710,
or Mellanox ConnectX-3, ConnectX-4, ConnectX-5.<br>
Older cheaper ones, might not support ASPM, which means they will not let
CPU reach higher states of power saving. X710 has good reputation on that,
but then it also has reputation that it is very VERY picky about cables and transceivers...
Some discussion [here,](https://forums.servethehome.com/index.php?threads/sfp-cards-with-aspm-support.36817/)
some guide [here.](https://www.reddit.com/r/homelab/comments/1jddpus/mellanox_nic_firmwareconfiguration_guide/)

</details>

---
---

# Other Guides

* https://perfectmediaserver.com/02-tech-stack/mergerfs/
* https://perfectmediaserver.com/03-installation/manual-install-ubuntu/
* https://www.youtube.com/watch?v=NQJkTiLXfgs
* https://thenomadcode.tech/mergerfs-snapraid-is-the-new-raid-5
* https://zackreed.me/snapraid-split-parity-sync-script/
* https://www.youtube.com/watch?v=Yt67zz9p0FU
* https://www.reddit.com/r/OpenMediaVault/comments/11gwi1g/significant_samba_speedperformance_improvement_by/
* https://blog.briancmoses.com/2025/11/diy-nas-2026-edition.html
* https://github.com/Chronial/snapraid-runner
