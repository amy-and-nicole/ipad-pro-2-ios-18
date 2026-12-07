#!/bin/zsh
# iPadOS 18.7.12 on iPad Pro (2nd gen, A10X): iPad7,1 (J120), iPad7,2 (J121), iPad7,3 (J207), iPad7,4 (J208).
#
# Structure from our iPhone 7 iOS 16 script (one tar, retries, per-ECID boot files); the iOS 18 steps
# (cryptex1/currend + dyld patch, Xystem volume + apfs_invert, keep 17 recoverable, pongo line)
# from Nick Chan's iPadOS 18 for iPad 6. See PORT_LOG.md.
#
# Inputs: run/artifacts/kernelcache.im4p (one kernelcache for all four models), run/artifacts/camfix.dylib,
# run/artifacts/ds.g9g + tools. Nothing else from the project tree: (install only) the 18.7.12 root and cryptex
# images are fetched into run/deps/18images and AEA-decrypted at run time (artifacts/tools/aeadec).
# Per-board LLB.im4p and sep-firmware.im4p and the four stock 17 device trees are pulled from the 17 IPSW, the
# iPad 7 (J172) device tree from the 18 IPSW (pzb: single zip members over HTTP ranges); the port's device tree
# is built at install time (p2tool dt). The 17 overlay tar is built at install time from files copied out of
# the 17.7.11 root image (downloaded once, deleted after).
# Runs on macOS 12 (Monterey) and newer, Intel and Apple Silicon. Tools: only stock macOS commands, artifacts/tools
# and what this script downloads (SSHRD_Script's Darwin tools, gaster, palera1n): no Homebrew, Python or Xcode.
# Sources: src/camfix (camfix.dylib), src/aea (aeadec), src/p2tool (p2tool); each has a build.sh (needs clang).
# The iPad must be on iPadOS 17.7.11 (21H461), set up and activated, no passcode.
#
# Env: VERBOSE=1 adds `-v wdt=-1` to the boot-args. SKIP_SEP=1 skips the sep_racer stage (diagnostic).
#      SEP_FILE=<path> sends a different sepOS (diagnostic).
#      P7STYLE=1 uses the iPhone 7 script's pongo stage (no fuse lock, palera1n_flags 0x4000001, -v wdt=-1 wlan.factory=1).

set -eo pipefail

# everything lives next to this script (artifacts/ ships with it; deps/, temp/, boot_* are created),
# whatever the folder is called or where it sits. ${0:A:h}: absolute folder of the script, symlinks resolved.
cd "${0:A:h}"
P="$PWD"

artifacts_path="$P/artifacts"          # shipped with the script (patched/compiled outputs)
deps_path="$P/deps"                    # downloads cached between runs
boot_base="$P/boot"                    # persistent per-ECID boot files

ipsw_17='https://updates.cdn-apple.com/2025SpringFCS/fullrestores/122-77166/DCA6CFE8-90E9-4B92-880D-3DE171798E40/iPad_Pro_HFR_17.7.11_21H461_Restore.ipsw'
ipsw_18='https://updates.cdn-apple.com/2026WinterFCS/97c69315-c496-45a3-9112-dca545d5188f/iPad_10.2_18.7.12_22H390_Restore.ipsw'
required_build=21H461
boot_args='serial=3 wlan.factory=1'
[[ -n "$VERBOSE" ]] && boot_args="-v wdt=-1 $boot_args"
# P7STYLE=1 (diagnostic): pongo stage exactly as the iPhone 7 script (no fuse lock, flags 0x4000001, no serial=3)
pongo_fuse='fuse lock'
p1_flags=0x1
if [[ -n "$P7STYLE" ]]
then
	boot_args='-v wdt=-1 wlan.factory=1'
	pongo_fuse=
	p1_flags=0x4000001
fi

rm -rf "$P/temp"
mkdir -p "$P/temp"
pushd "$P/temp" > /dev/null

# function-level EXIT traps (mount cleanup) must not replace this script-level one
setopt local_traps
trap 'killall iproxy 2> /dev/null' EXIT

# MARK: utilities

function user_message
{
	echo "\e[35m$1\e[0m" >&2
}

function user_prompt_enter
{
	echo -n "\e[35m($1) \e[0m"
	read
}

function user_prompt_yes_no
{
	echo -n "\e[35m($1 y/n) \e[0m"
	read answer
	[[ "$answer" == y || "$answer" == Y ]]
}

function user_countdown
{
	for count in {$1..1}
	do
		user_message "$count..."
		sleep 1
	done
}

function user_dfu_helper
{
	while [[ "$(irecovery -q 2> /dev/null)" != *'MODE: DFU'* ]]
	do
		user_prompt_enter 'no dfu device found, enter for instructions'

		user_message 'get ready'
		user_countdown 3

		user_message 'hold \e[4mtop button\e[24m + \e[4mhome button\e[24m'
		user_countdown 10

		user_message 'release \e[4mtop button\e[24m, keep holding \e[4mhome button\e[24m'
		user_countdown 10
	done
}

function get_dfu_ecid
{
	irecovery -q | grep '^ECID:' | cut -d x -f 2 | sed 's/^0*//;y/abcdef/ABCDEF/'
}

function check_model
{
	local raw="$(irecovery -q | grep '^MODEL:' | awk '{print $2}')"
	case "$raw" in
		j120ap|j121ap) model="$raw"; llb_family=j120 ;;   # iPad7,1 / iPad7,2 (12.9")
		j207ap|j208ap) model="$raw"; llb_family=j207 ;;   # iPad7,3 / iPad7,4 (10.5")
		*) user_message "this script supports iPad7,1/2/3/4 (j120/j121/j207/j208) only; found '$raw'"; exit 1 ;;
	esac
}

# wait until a DFU/Recovery device answers irecovery (USB re-enumerates slowly on macOS 26)
function wait_irecovery
{
	local i
	for i in {1..60}
	do
		irecovery -q > /dev/null 2>&1 && return 0
		sleep 0.25
	done
	return 1
}

# irecovery send/command, retried while the device re-enumerates
function irec
{
	local i
	for i in {1..8}
	do
		wait_irecovery || true
		irecovery "$@" > /dev/null 2>&1 && return 0
		sleep 0.5
	done
	user_message "irecovery $* failed"
	return 1
}

# boot the SSH ramdisk from the images sshrd.sh built (done here, not via `sshrd.sh boot`, so each
# irecovery step waits for the device to come back — the stock boot's fixed sleeps are too short on
# macOS 26 / Darwin 27 and drop the device mid-handoff). Sequence matches sshrd.sh for CPID 0x8011.
function boot_sshrd_images
{
	local R="$PWD/sshramdisk"
	user_message 'pwning and booting the SSH ramdisk'
	gaster pwn > /dev/null
	gaster reset > /dev/null 2>&1 || true

	irec -f "$R/iBSS.img4"
	sleep 2
	irec -f "$R/iBEC.img4"
	irec -c go
	sleep 3                       # device re-enumerates from pwnDFU into iBEC (shows as Recovery)

	irec -f "$R/logo.img4"
	irec -c 'setpicture 0x1'
	irec -f "$R/ramdisk.img4"
	irec -c ramdisk
	irec -f "$R/devicetree.img4"
	irec -c devicetree
	irec -f "$R/trustcache.img4"
	irec -c firmware
	irec -f "$R/kernelcache.img4"
	irec -c bootx
}

function boot_ssh_ramdisk
{
	user_dfu_helper
	check_model

	pushd SSHRD_Script > /dev/null
	# No admin password: for 16.1+ ramdisks sshrd.sh copies the ramdisk into a new HFS+ image with
	# `hdiutil create -copyuid root` (root copy = password prompt). The 17.7 ramdisk is APFS with ~44 MB free
	# and the SSH files need ~37 MB, so add them to a plain copy of Apple's image instead: Apple's files stay
	# root-owned (what -copyuid root was for); the SSH files are written through an -owners off mount either
	# way. `hdiutil resize -sectors min` is HFS+-only, so it goes too. -nobrowse keeps Finder/Spotlight out.
	sed -i '' \
		-e 's|^\( *\)hdiutil create .*-copyuid root work/ramdisk1\.dmg$|\1:|' \
		-e 's|^\( *\)hdiutil attach -mountpoint /tmp/SSHRD work/ramdisk\.dmg -owners off$|\1hdiutil attach -nobrowse -mountpoint /tmp/SSHRD work/ramdisk.dmg -owners off|' \
		-e 's|^\( *\)hdiutil attach -mountpoint /tmp/SSHRD work/ramdisk1\.dmg -owners off$|\1cp work/ramdisk.dmg work/ramdisk1.dmg \&\& hdiutil attach -nobrowse -mountpoint /tmp/SSHRD work/ramdisk1.dmg -owners off|' \
		-e 's|^\( *\)hdiutil resize -sectors min work/ramdisk1\.dmg$|\1:|' \
		sshrd.sh
	if grep -q 'copyuid' sshrd.sh || (( $(grep -c 'cp work/ramdisk.dmg work/ramdisk1.dmg' sshrd.sh) != 1 ))
	then
		user_message 'unexpected sshrd.sh (could not switch its ramdisk build to the no-password path)'
		exit 1
	fi
	./sshrd.sh 17.7
	boot_sshrd_images
	popd > /dev/null

	sleep 15

	set +e
	killall iproxy 2> /dev/null
	set -e
	iproxy 2222 22 > /dev/null &

	sleep 5
}

function ios_ssh
{
	for retry in {1..5}
	do
		sshpass -p alpine ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -p 2222 root@localhost "$@" && return

		user_message "ssh command failed ($*), retrying"
		sleep 5
	done

	user_message 'giving up'
	exit 1
}

function ios_ssh_try
{
	# one attempt, failure is an answer (for probes like `test -e`)
	sshpass -p alpine ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -p 2222 root@localhost "$@"
}

function ios_scp_to
{
	# (not `scp | grep`: with pipefail, scp's own exit 1 made that test always fail; and not `*-O*`:
	# macOS lists the flag inside the group "[-346ABCOpqRrsTv]")
	local extra_args=()
	[[ "$(scp 2>&1)" == *O* ]] && extra_args=(-O)

	for retry in {1..5}
	do
		sshpass -p alpine scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -P 2222 $extra_args "$1" "root@localhost:$2" && return

		user_message "scp command failed ($1 -> $2), retrying"
		sleep 5
	done

	user_message 'giving up'
	exit 1
}

# one member of a remote zip (IPSW) over HTTP ranges, with SSHRD_Script's pzb: <url> <member path> <out file>
function zip_get
{
	local d="${deps_path:?}/.zip_get"
	user_message "fetching ${2:t}"
	rm -rf "${d:?}"; mkdir -p "$d"
	( cd "$d" && "$deps_path/SSHRD_Script/Darwin/pzb" -g "$2" "$1" ) || true   # (pzb shows its own progress)
	[[ -s "$d/${2:t}" ]] || { user_message "failed to fetch $2"; exit 1 }
	mv "$d/${2:t}" "$3"
	rm -rf "${d:?}"
}

# MARK: dependencies

function check_and_get_deps
{
	if [[ $(arch) == arm64 ]] && ! arch -x86_64 true 2> /dev/null
	then
		user_message 'please install rosetta and re-run the script'
		open -b com.apple.OAHSoftwareUpdateApp
		exit 1
	fi

	# stock macOS only (all present on macOS 12+); everything else comes from artifacts/tools or deps/
	for tool in curl unzip codesign hdiutil df
	do
		command -v $tool > /dev/null || { user_message "missing $tool"; exit 1 }
	done

	for f in "$artifacts_path/kernelcache.im4p" \
	         "$artifacts_path/camfix.dylib" \
	         "$artifacts_path/ds.g9g" \
	         "$artifacts_path/tools/openra1n" \
	         "$artifacts_path/tools/iBootpatch2" \
	         "$artifacts_path/tools/pongoterm" \
	         "$artifacts_path/tools/aeadec" \
	         "$artifacts_path/tools/p2tool"
	do
		[[ -e "$f" ]] || { user_message "missing input: $f"; exit 1 }
	done
	xattr -cr "$artifacts_path/tools"
	chmod +x "$artifacts_path/tools/"*

	# our tools first, so the user's own irecovery/gaster/iproxy/sshpass/img4/palera1n/pzb are never picked
	# (SSHRD_Script/Darwin is used from deps/ until it is copied into temp/ at the end of this function)
	path=("$artifacts_path/tools" "$deps_path/SSHRD_Script/Darwin" "$deps_path" $path)

	if [[ ! -e "$deps_path/.complete" ]]
	then
		user_prompt_enter 'missing shared dependencies, enter to fetch them'

		# keep what has its own completion check: 17files/ (120 MB), 18images/ (10.8 GB)
		find "$deps_path" -mindepth 1 -maxdepth 1 ! -name 17files ! -name 18images -exec rm -rf {} + 2> /dev/null || true
		mkdir -p "$deps_path"
		pushd "$deps_path" > /dev/null

		user_message 'fetching shared dependencies'

		curl -Lf 'https://github.com/verygenericname/SSHRD_Script/archive/d99ec4a19172b87d80fd9dea25eabf39291425a0.zip' | tar xf -
		mv SSHRD_Script-* SSHRD_Script
		curl -Lf 'https://github.com/verygenericname/sshtars/archive/9f9551a14a268148d920370635e9c1bce33bf49c.zip' | tar xf -
		mv sshtars-*/* SSHRD_Script/sshtars
		rmdir sshtars-*
		chmod +x SSHRD_Script/Darwin/*
		# same URL sshrd.sh uses on its first run; needed earlier for decrypt_llb_key
		curl -LfO 'https://nightly.link/verygenericname/gaster/workflows/makefile/main/gaster-Darwin.zip'
		unzip -o -q gaster-Darwin.zip gaster -d SSHRD_Script/Darwin
		rm gaster-Darwin.zip
		chmod +x SSHRD_Script/Darwin/gaster

		curl -LfO 'https://github.com/asdfugil/ipad6-ipados18/releases/download/2025.11.17/Pongo.bin'
		curl -LfO 'https://github.com/asdfugil/ipad6-ipados18/releases/download/2025.11.17/ramdisk.dmg'
		curl -LfO 'https://github.com/asdfugil/ipad6-ipados18/releases/download/2025.11.17/checkra1n-kpf-pongo'
		curl -LfO 'https://github.com/asdfugil/ipad6-ipados18/releases/download/2025.11.17/binpack.dmg'
		curl -LfO 'https://sep.lol/files/releases/v1.0.4/046aaa68a518c270f3050363c4ce6e0eab0129797a8a0b711f1e9f526266970c47eb4b482298d620e9b8d6546f764fd3/sep_racer'
		curl -LfO 'https://github.com/palera1n/palera1n/releases/download/v2.4/palera1n-macos-universal'
		chmod +x palera1n-macos-universal

		# AVE is iPadOS 18's; LLB/SEP are fetched below (incrementally, so adding a new board later
		# doesn't force a full redownload of everything else).
		zip_get "$ipsw_18" Firmware/ave/AppleAVE2FW_H9.im4p AVE.im4p

		touch .complete
		popd > /dev/null
	fi

	# (deps from older runs may have SSHRD_Script's tools without +x; zip_get runs pzb from here)
	chmod +x "$deps_path/SSHRD_Script/Darwin/"*

	# Per-board LLB + SEP + stock device trees from the 17 IPSW (HTTP ranges, each ~0.1-2 MB). Fetched
	# outside the .complete guard so adding a new board family is incremental. Families: j120 covers
	# iPad7,1+iPad7,2 (12.9"), j207 covers iPad7,3+iPad7,4 (10.5").
	local fam m
	for fam in j120 j207
	do
		[[ -s "$deps_path/LLB.$fam.im4p"          ]] || zip_get "$ipsw_17" "Firmware/all_flash/LLB.$fam.RELEASE.im4p" "$deps_path/LLB.$fam.im4p"
		[[ -s "$deps_path/sep-firmware.$fam.im4p" ]] || zip_get "$ipsw_17" "Firmware/all_flash/sep-firmware.$fam.RELEASE.im4p" "$deps_path/sep-firmware.$fam.im4p"
	done
	for m in j120ap j121ap j207ap j208ap
	do
		[[ -s "$deps_path/DeviceTree.$m.im4p" ]] || zip_get "$ipsw_17" "Firmware/all_flash/DeviceTree.$m.im4p" "$deps_path/DeviceTree.$m.im4p"
	done
	# iPad 7 (J172) 18.7.12 device tree: the source of the 18-only properties and /osenvironments
	# that `p2tool dt` adds to the stock 17 tree
	[[ -s "$deps_path/DeviceTree.j172ap.18.im4p" ]] || zip_get "$ipsw_18" Firmware/all_flash/DeviceTree.j172ap.im4p "$deps_path/DeviceTree.j172ap.18.im4p"

	cp -R "$deps_path/SSHRD_Script" .
	chmod -R +x SSHRD_Script

	cp "$deps_path/Pongo.bin" "$deps_path/sep_racer" "$deps_path/checkra1n-kpf-pongo" "$deps_path/ramdisk.dmg" "$deps_path/binpack.dmg" .
	# sep-firmware.im4p is copied later by copy_sep (needs the model from check_model)

	path=("$artifacts_path/tools" "$PWD/SSHRD_Script/Darwin" "$deps_path" ${path:#$deps_path/SSHRD_Script/Darwin})

	for tool in img4 iBoot64Patcher irecovery gaster iproxy sshpass pzb
	do
		[[ "$(command -v $tool)" == "$PWD/SSHRD_Script/Darwin/$tool" ]] || { user_message "missing $tool in SSHRD_Script"; exit 1 }
	done
}

# install-only inputs (booting an installed iPad needs none of these)
function check_install_deps
{
	# iPadOS 18.7.12 iPad 7 root (094-32804) + SystemOS (094-33089) + AppOS (094-32850) cryptexes,
	# from the 18 IPSW (7.5 GB). Root and SystemOS are AEA-encrypted (decrypted with artifacts/tools/aeadec).
	local f d18="$deps_path/18images"
	if [[ ! -e "$d18/.complete" ]]
	then
		# peak use is ~14.5 GB (each .aea is deleted once decrypted; 10.8 GB stays)
		local free_gb=$(( $(df -k "$deps_path" | awk 'NR == 2 { print $4 }') / 1024 / 1024 ))
		(( free_gb >= 20 )) || { user_message "the iPadOS 18 images need about 20 GB free; only $free_gb GB free"; exit 1 }
		user_prompt_enter 'missing the iPadOS 18 images (7.5 GB download, 10.8 GB on disk), enter to fetch them'

		rm -rf "$d18"
		mkdir -p "$d18"
		for f in 094-32804-046.dmg.aea 094-33089-046.dmg.aea 094-32850-046.dmg
		do
			zip_get "$ipsw_18" $f "$d18/$f"
		done

		# The AEA keys are fixed per file: what Apple's key service (wkms.sd.apple.com) returns for the
		# auth data in each file's header (got with ipsw 3.1.754 `fw aea --key`, 2026-12-04). aeadec checks
		# every MAC and segment hash while decrypting, so a damaged download fails here (and the next run
		# starts 18images over, since .complete isn't written).
		user_message 'decrypting the iPadOS 18 root and SystemOS images'
		local -A aea_key=(
			094-32804-046.dmg a1c7a0012d0b8af3fef55a15b26313eea319420652052767bfa7f3d1b7ca5e0f
			094-33089-046.dmg 8d557e8961135eba5002a9e18527b8d9231da981d97791cf2d646a2f9e3be5b0
		)
		for f in 094-32804-046.dmg 094-33089-046.dmg
		do
			aeadec "$d18/$f.aea" "$d18/$f" "${aea_key[$f]}" || { user_message "failed to decrypt $f.aea"; exit 1 }
			rm "$d18/$f.aea"
		done
		touch "$d18/.complete"
	fi

	# J12x/J20x files from the 17.7.11 root image (044-76040-038.dmg, downloaded, mounted read-only, deleted after).
	# The paths: all J12x model files + the Wi-Fi BCM4355 C0 firmware + joy configs + the 17 downgrades
	# (Wallpaper, BlueTool; Audio/Plug-Ins for BorealisOwlPlugIn only) + the Mav16 bbfw. ~1150 regular files, 120 MB.
	if [[ ! -e "$deps_path/17files/.complete" ]]
	then
		local d17="${deps_path:?}/17files"
		local out="$d17/21H461__iPad7,1_2_3_4"
		local free_gb=$(( $(df -k "$deps_path" | awk 'NR == 2 { print $4 }') / 1024 / 1024 ))
		(( free_gb >= 8 )) || { user_message "the iPadOS 17 root image needs about 8 GB free; only $free_gb GB free"; exit 1 }
		user_message 'fetching the iPadOS 17.7.11 root image (about 5 GB, deleted once the needed files are copied)'
		rm -rf "${d17:?}"
		mkdir -p "$out" "$d17/mnt"
		zip_get "$ipsw_17" 044-76040-038.dmg "$d17/root17.dmg"
		hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$d17/mnt" "$d17/root17.dmg" > /dev/null || { user_message 'failed to mount the iPadOS 17 root image'; exit 1 }
		trap "hdiutil detach '$d17/mnt' -quiet 2> /dev/null" EXIT
		# case-insensitive, regular files only (as the earlier ranged extraction)
		local pat='^(.*j(120|121|207|208)[^/]*(/.*)?|System/Library/DriverExtensions/com\.apple\.DriverKit-AppleBCMWLAN\.dext/(Firmware/C-4355__s-C0/.*|PlatformConfig/iOS/joy[ab]-PlatformConfig\.plist)|Library/Wallpaper/.*|Library/Audio/Plug-Ins/.*|usr/sbin/BlueTool|usr/standalone/update/vinyl_02_Mav16\.Release\.bbfw)$'
		( cd "$d17/mnt" && find . -type f | sed 's|^\./||' | LC_ALL=C grep -E -i "$pat" ) > "$d17/list.txt" || true
		(( $(wc -l < "$d17/list.txt") > 1000 )) || { user_message "only $(wc -l < "$d17/list.txt") files matched in the iPadOS 17 root image"; exit 1 }
		tar --no-mac-metadata -cf - -C "$d17/mnt" -T "$d17/list.txt" | tar -xf - -C "$out"
		hdiutil detach "$d17/mnt" -quiet
		trap - EXIT
		rmdir "$d17/mnt"
		rm "$d17/root17.dmg" "$d17/list.txt"
		touch "$d17/.complete"
	fi
}

# MARK: install-time Mac-side prep

# 18 iPad 7 paths the 17 overlay must replace wholesale (the run script deletes them on the new
# volume before extracting the tar, so no leftover 18 files remain).
# Reasons: Wallpaper -- the 18 iPad 7 root only has 810x1080 assets and J121 is 1024x1366;
# BlueTool -- the "fix bluetooth" downgrade (iPad 6 port).
# VirtualAudio.plugin -- 17's, PATCHED (see build_rootfs). 18's VirtualAudio plays sound but forces
# HardwareOnly volume on J121 ("physical device does not support HW volume"), so there is no volume
# control; stock 17's crashes 18's audiomxd (NULL localized port name -> CFStringAppend). Only the
# HAL/VirtualAudio.plugin folder is replaced: 18's Plug-Ins folder otherwise stays and
# BorealisOwlPlugIn.driver (17, absent from 18) comes in through the copy-if-missing walk.
replace_dirs=(Library/Wallpaper Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin)
replace_files=(usr/sbin/BlueTool)

function prepare_images
{
	user_message 'preparing images and system_patch.tar'

	# big files stay where they are (hard links, not 11 GB copies; deps/ and temp/ share a volume)
	ln "$deps_path/18images/094-32804-046.dmg" root.dmg
	ln "$deps_path/18images/094-33089-046.dmg" os.dmg
	ln "$deps_path/18images/094-32850-046.dmg" app.dmg

	# patched dyld: cryptex1/current -> cryptex1/currend (iPad 6 scheme; keeps 17 recoverable).
	# Derived from the 18.7.12 root, so it is rebuilt here rather than shipped. Rebuilding is one
	# string replace + codesign.
	mkdir -p rootmnt stage/usr/lib stage/usr/libexec stage/usr/share/camfix stage/private/etc/rc.d stage/System/Library/Frameworks/LocalAuthentication.framework/Support/ModulePlugins/ModuleACM.bundle
	hdiutil attach -readonly -nobrowse -noautoopen -mountpoint rootmnt root.dmg > /dev/null
	trap 'hdiutil detach rootmnt -quiet 2> /dev/null' EXIT
	cp rootmnt/usr/lib/dyld dyld.orig
	cp rootmnt/private/var/staged_system_apps/Camera.app/Camera camera.orig
	cp rootmnt/System/Library/Frameworks/LocalAuthentication.framework/Support/ModulePlugins/ModuleACM.bundle/ModuleACM moduleacm.orig
	cp rootmnt/usr/libexec/lockdownd lockdownd.orig
	hdiutil detach rootmnt -quiet
	trap - EXIT
	rmdir rootmnt
	local n="$(LC_ALL=C grep -a -c 'cryptex1/current' dyld.orig || true)"
	[[ "$n" == 1 ]] || { user_message "expected 1 'cryptex1/current' in dyld, found $n"; exit 1 }
	LC_ALL=C sed 's|cryptex1/current|cryptex1/currend|' dyld.orig > stage/usr/lib/dyld
	[[ "$(stat -f %z dyld.orig)" == "$(stat -f %z stage/usr/lib/dyld)" ]] || { user_message 'dyld size changed'; exit 1 }
	chmod 755 stage/usr/lib/dyld
	# same effect as the iPad 6 README's `ldid -Icom.apple.dyld -S` (ad-hoc, no entitlements)
	codesign -f -s - --pagesize 4096 -i com.apple.dyld stage/usr/lib/dyld 2> /dev/null

	# staged_system_apps mover: palera1n's jbinit runs this once at first boot (iPhone 7 work)
	cat > stage/private/etc/rc.d/move_staged_apps.sh <<'EOF'
#!/cores/binpack/bin/sh
set -e
/sbin/mount -uw /
/cores/binpack/bin/rm -rf /private/var/staged_system_apps
/cores/binpack/bin/mv /staged_system_apps /private/var
/cores/binpack/bin/rm /private/etc/rc.d/move_staged_apps.sh
EOF
	chmod 755 stage/private/etc/rc.d/move_staged_apps.sh

	# camfix (rear camera in the Camera app). iOS 18 AVFCapture's AVGestalt feature table has no
	# J120/J121 row (lookup by hw.model minus "AP"), so CameraUI reports no rear camera.
	# artifacts/camfix.dylib (source: src/camfix/camfix.c, built by src/camfix/build.sh) rewrites the "J171-J172" (iPad 7) row
	# to "J121-J171-J172" in memory. Camera.app only exists after installd installs it from
	# staged_system_apps at first boot, so: build the patched binary here (weak LC_LOAD_DYLIB
	# /usr/lib/camfix.dylib, re-signed with Camera's own entitlements), and an rc.d script copies it
	# over the installed Camera on every boot where it is missing (first boot, or after a reinstall).
	cp "$artifacts_path/camfix.dylib" stage/usr/lib/camfix.dylib
	chmod 755 stage/usr/lib/camfix.dylib
	codesign -d --entitlements :- camera.orig > camera.ents.xml 2> /dev/null
	plutil -lint -s camera.ents.xml || { user_message 'could not read Camera entitlements'; exit 1 }
	p2tool addweak camera.orig stage/usr/share/camfix/Camera /usr/lib/camfix.dylib || { user_message 'Camera load-command patch failed'; exit 1 }
	chmod 755 stage/usr/share/camfix/Camera
	codesign -f -s - --entitlements camera.ents.xml -i com.apple.camera stage/usr/share/camfix/Camera 2> /dev/null
	codesign -v stage/usr/share/camfix/Camera || { user_message 'Camera re-sign failed'; exit 1 }
	rm camera.orig camera.ents.xml

	# every boot: wait (up to 10 min, in the background) for installd to put Camera.app in place,
	# then swap in the patched binary if the installed one doesn't load camfix yet
	cat > stage/private/etc/rc.d/camfix.sh <<'EOF'
#!/cores/binpack/bin/sh
(
i=0
while [ $i -lt 120 ]
do
	for c in /private/var/containers/Bundle/Application/*/Camera.app/Camera
	do
		[ -f "$c" ] || continue
		/cores/binpack/usr/bin/grep -q camfix.dylib "$c" && exit 0
		# overwrite in place: keeps installd's owner (_installd) and mode
		/cores/binpack/bin/cat /usr/share/camfix/Camera > "$c"
		exit 0
	done
	/cores/binpack/bin/sleep 5
	i=$((i + 1))
done
) > /dev/null 2>&1 &
exit 0
EOF
	chmod 755 stage/private/etc/rc.d/camfix.sh

	# passcode (and so Touch ID enrolment). Setting a passcode starts with a DTO (Stolen Device
	# Protection) ratchet arm: coreauthd's ModuleACM sends a DTO config to the SEP (ACM cmd 40,
	# setData:type:9). The 17.7.11 J121 sepOS rejects it (-20), so "Turn Passcode On" did nothing.
	# DTO isn't supported on this device anyway: skip that one call and report success.
	# 0x3404: bl <setData:type:error:> -> mov w0,#1 (18.7.12 22H390 ModuleACM).
	cp moduleacm.orig stage/System/Library/Frameworks/LocalAuthentication.framework/Support/ModulePlugins/ModuleACM.bundle/ModuleACM
	p2tool patch stage/System/Library/Frameworks/LocalAuthentication.framework/Support/ModulePlugins/ModuleACM.bundle/ModuleACM 0x3404 b7760094 20008052 || { user_message 'ModuleACM patch failed (not 18.7.12?)'; exit 1 }
	chmod 755 stage/System/Library/Frameworks/LocalAuthentication.framework/Support/ModulePlugins/ModuleACM.bundle/ModuleACM
	codesign -f -s - --pagesize 4096 -i com.apple.LocalAuthentication.ModuleACM stage/System/Library/Frameworks/LocalAuthentication.framework/Support/ModulePlugins/ModuleACM.bundle/ModuleACM 2> /dev/null
	codesign -v stage/System/Library/Frameworks/LocalAuthentication.framework/Support/ModulePlugins/ModuleACM.bundle/ModuleACM || { user_message 'ModuleACM re-sign failed'; exit 1 }
	rm moduleacm.orig

	# Mac pairing / Trust this computer. lockdownd's Trust flow evaluates LAPolicy 1028 (0x404),
	# which maps to "LocationBasedTrustComputer" (Stolen Device Protection). The 17.7.11 J121 sepOS
	# can't satisfy the ACM verify for it (-3), so entering the passcode at the Trust prompt always
	# failed and the device could not pair (no idevice* tooling, no backups). Use plain policy 2
	# (DeviceOwnerAuthentication) instead. Needs lockdownd's own entitlements to re-sign.
	# 0x177d0: mov w9,#0x404 -> mov w9,#2 (18.7.12 22H390 lockdownd).
	codesign -d --entitlements :- lockdownd.orig > lockdownd.ents.xml 2> /dev/null
	plutil -lint -s lockdownd.ents.xml || { user_message 'could not read lockdownd entitlements'; exit 1 }
	cp lockdownd.orig stage/usr/libexec/lockdownd
	p2tool patch stage/usr/libexec/lockdownd 0x177d0 89808052 49008052 || { user_message 'lockdownd patch failed (not 18.7.12?)'; exit 1 }
	chmod 755 stage/usr/libexec/lockdownd
	codesign -f -s - --pagesize 4096 --entitlements lockdownd.ents.xml -i com.apple.lockdownd stage/usr/libexec/lockdownd 2> /dev/null
	codesign -v stage/usr/libexec/lockdownd || { user_message 'lockdownd re-sign failed'; exit 1 }
	rm lockdownd.orig lockdownd.ents.xml

	# root:wheel, only the new rc.d folder gets a dir entry; existing folders keep their 18 mode/owner
	tar --no-mac-metadata --uid 0 --gid 0 --uname root --gname wheel -cf system_patch.tar -C stage ./usr/lib/dyld ./usr/lib/camfix.dylib ./usr/libexec/lockdownd ./usr/share/camfix ./private/etc/rc.d ./System/Library/Frameworks/LocalAuthentication.framework/Support/ModulePlugins/ModuleACM.bundle/ModuleACM
	rm -rf stage
}

function build_rootfs
{
	user_message 'building 17 overlay tar (~1150 files, from ranged 17 extraction)'

	local src="$deps_path/17files/21H461__iPad7,1_2_3_4"
	[[ -d "$src" ]] || { user_message "missing $src"; exit 1 }

	# mount 18 root read-only to see which paths already exist (cp -an semantics)
	mkdir -p rootmnt_ro
	hdiutil attach -readonly -nobrowse -noautoopen -mountpoint rootmnt_ro root.dmg > /dev/null
	trap 'hdiutil detach rootmnt_ro -quiet 2> /dev/null' EXIT

	rm -rf overlay
	mkdir -p overlay

	# Walk the 17 J121 files and copy into overlay/ unless 18 already has the path. The replace_dirs
	# and replace_files always win over 18 (those paths are removed on device before extract).
	# Symlinks are included (cp -a keeps them as links). The -L test catches 18 symlinks that look
	# dangling from the Mac (e.g. pointing into the cryptex), which -e alone reports as missing.
	local in_replace p rel d
	find "$src" \( -type f -o -type l \) ! -name .DS_Store | while IFS= read -r p; do
		rel="${p#$src/}"
		in_replace=0
		for d in "${replace_dirs[@]}" "${replace_files[@]}"; do
			[[ "$rel" == "$d" || "$rel" == "$d/"* ]] && in_replace=1 && break
		done
		if (( ! in_replace )) && [[ -e "rootmnt_ro/$rel" || -L "rootmnt_ro/$rel" ]]
		then
			continue
		fi
		mkdir -p "overlay/$(dirname "$rel")"
		cp -a "$p" "overlay/$rel"
	done

	hdiutil detach rootmnt_ro -quiet
	rmdir rootmnt_ro
	trap - EXIT

	# 17 VirtualAudio patch: its localized-port-name lookup (CFBundleCopyLocalizedString, then
	# CFStringCompare with the key) returns NULL on a miss, and on 18 every lookup misses ("loctable
	# overridden by installed files"), so audiomxd crashes appending the 'pmbi' name. NOP the
	# `cbz x0` at 0x26542c so a miss returns the key string instead. Re-signed ad-hoc (the stock one is
	# ad-hoc and not in 18's trust cache either).
	local va=overlay/Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin
	[[ -f "$va/VirtualAudio" ]] || { user_message "17 VirtualAudio missing from overlay"; exit 1 }
	p2tool patch "$va/VirtualAudio" 0x26542c e00000b4 1f2003d5 || { user_message 'VirtualAudio patch failed'; exit 1 }
	codesign -f -s - --pagesize 4096 -i com.apple.audio.CoreAudio.VirtualAudio "$va" 2> /dev/null
	codesign -v "$va" || { user_message 'VirtualAudio re-sign failed'; exit 1 }

	# EventTimingProfiles symlinks: 17's J120/J121/J207/J208 are pointed at 18's J171/J172 (iPad 7
	# timing). J12x/J20x are all 120 Hz and the iPad 7 is 60 Hz; if touch/pencil lag, the 17 profiles
	# in $src can be dropped in instead.
	mkdir -p overlay/System/Library/EventTimingProfiles
	for pair in J120:J171 J121:J172 J207:J171 J208:J172
	do
		for kind in Default Touch Pencil
		do
			# -sf: overwrite the 17 J120/J121 plists that may have been copied from deps/17files
			# with a symlink to 18's own J171/J172 profiles (iPad 7 timing, same as the iPad 6 port)
			ln -sf "${pair#*:}.$kind.plist" "overlay/System/Library/EventTimingProfiles/${pair%:*}.$kind.plist"
		done
	done

	# A10X (G9G) driver shaders: the 18.7.12 AGXMetalA10.bundle only ships ds.g9p (iPad 7), and
	# without ds.g9g Metal fails ("driver shader binary file not found ... for extension g9g") and
	# CoreAnimation falls back to the software renderer. ds.g9g comes from tvOS 18.6 (AppleTV6,2).
	mkdir -p overlay/System/Library/Extensions/AGXMetalA10.bundle
	cp "$artifacts_path/ds.g9g" overlay/System/Library/Extensions/AGXMetalA10.bundle/ds.g9g
	chmod 644 overlay/System/Library/Extensions/AGXMetalA10.bundle/ds.g9g

	tar --no-mac-metadata --uid 0 --gid 0 --uname root --gname wheel -cf j121_overlay.tar -C overlay .
	rm -rf overlay
}

# MARK: boot existing ipados 18

function boot_device
{
	while true
	do
		user_dfu_helper
		check_model

		# failures here fall through to the mode checks below and retry (not set -e exits)
		openra1n "$PWD/Pongo.bin" || true
		sleep 5

		if [[ "$(irecovery -q 2> /dev/null)" != *'MODE: DFU'* ]]
		then
			user_message 'something went wrong with pwndfu, please retry'
			continue
		fi

		irec -f "$persistent_path/llb.img4" || true
		sleep 5

		if [[ "$(irecovery -q 2> /dev/null)" != *'MODE: DFU'* ]]
		then
			user_message 'something went wrong with yolodfu, please retry'
			irecovery -c 'setenv auto-boot true' > /dev/null 2>&1 || true
			irecovery -c saveenv > /dev/null 2>&1 || true
			continue
		fi

		break
	done

	palera1n-macos-universal -f -p -k Pongo.bin

	# fuse lock + sep_racer with the 17.7.11 sepOS for the board family (extracted from the 17 IPSW), then palera1n KPF, ramdisk, binpack
	# SKIP_SEP=1 (diagnostic) leaves out the sep_racer stage
	local sep_stage="/send sep_racer
modload
/send sep-firmware.im4p
sep payload
sep sep_flag 0x12
sep pwn
"
	[[ -n "$SKIP_SEP" ]] && { user_message 'SKIP_SEP: not running sep_racer (diagnostic)'; sep_stage= }

	pongoterm <<< "$pongo_fuse
$sep_stage
/send checkra1n-kpf-pongo
modload
palera1n_flags $p1_flags

/send ramdisk.dmg
ramdisk

/send binpack.dmg
overlay

xargs $boot_args

xfb
bootx" 2>&1 | while read line
	do
		echo "$line"
		if [[ "$line" == *'[Disconnected]'* ]]
		then
			killall pongoterm
		fi
	done
}

# MARK: device info (over ssh)

function find_apfs_names
{
	# 17 ramdisks name the container disk1 (iPad 6 port); older ones disk0s1 (iPhone 7 work)
	if ios_ssh_try test -e /dev/disk1s1
	then
		vol_prefix=/dev/disk1s
	else
		vol_prefix=/dev/disk0s1s
	fi
	physical_store=/dev/disk0s1

	# Find Preboot by probing: it has `/active`. The iPad 6 port's Preboot is at ${vol_prefix}5,
	# but J121 has FactoryData there and Preboot at ${vol_prefix}6, so we discover instead of
	# hardcoding. Skip s2 (Data, huge/encrypted — mount_apfs hangs on this port) and the system
	# volume ${vol_prefix}1. Tries up to s9 to cover other layouts.
	preboot_vol=
	for n in 5 6 4 3 7 9
	do
		local d="${vol_prefix}${n}"
		ios_ssh_try /sbin/mount_apfs -o ro "$d" /mnt6 > /dev/null 2>&1 || continue
		if ios_ssh_try test -e /mnt6/active
		then
			preboot_vol="$d"
			ios_ssh /sbin/umount /mnt6
			break
		fi
		ios_ssh /sbin/umount /mnt6
	done
	[[ -n "$preboot_vol" ]] || { user_message 'failed to find the Preboot volume (no /active file on any disk1sN)'; exit 1 }
}

function get_boot_info
{
	user_message 'copying ticket'

	# img4 nonce/blob partition: disk2 on 17 ramdisks (iPad 6), disk1 on 16 (iPhone 7)
	local found=
	for blob_disk in /dev/disk2 /dev/disk1
	do
		ios_ssh_try cat $blob_disk > blobs.bin 2> /dev/null || continue
		if img4 -i blobs.bin -m im4m > /dev/null 2>&1 && [[ -s im4m ]]
		then
			found=1
			break
		fi
	done
	[[ -n "$found" ]] || { user_message 'failed to find the onboard IM4M'; exit 1 }

	find_apfs_names

	user_message 'mounting volumes'

	ios_ssh /sbin/mount_apfs -o ro ${vol_prefix}1 /mnt1
	ios_ssh /sbin/mount_apfs -o ro "$preboot_vol" /mnt6

	ios_ssh cat /mnt1/System/Library/CoreServices/SystemVersion.plist > SystemVersion.plist
	local build="$(/usr/libexec/PlistBuddy -c 'Print :ProductBuildVersion' SystemVersion.plist 2> /dev/null || true)"
	if [[ "$build" != $required_build ]]
	then
		user_message "the iPad must be on iPadOS 17.7.11 ($required_build); found '$build'"
		exit 1
	fi

	preboot_folder="$(ios_ssh cat /mnt6/active)"
	if [[ -z "$preboot_folder" ]]
	then
		user_message 'failed to get preboot folder name'
		exit 1
	fi

	# cellular boards (iPad7,2 / iPad7,4) need Mav16 baseband; WiFi-only boards (iPad7,1 / iPad7,3) don't
	if [[ "$model" == j121ap || "$model" == j208ap ]]
	then
		if ios_ssh_try test -e /mnt6/$preboot_folder/usr/local/standalone/firmware/Baseband/Mav16
		then
			user_message 'found Mav16 baseband firmware in preboot (kept as is)'
		else
			user_message 'note: no Mav16 baseband firmware folder in preboot; cellular may not work'
		fi
	fi

	user_message 'unmounting volumes'

	ios_ssh /sbin/umount /mnt1
	ios_ssh /sbin/umount /mnt6

	function swap_8_hex_bytes
	{
		echo "${1:14:2}${1:12:2}${1:10:2}${1:8:2}${1:6:2}${1:4:2}${1:2:2}${1:0:2}"
	}

	ecid="$(swap_8_hex_bytes "$(img4 -i blobs.bin -q ECID)" | sed 's/^0*//;y/abcdef/ABCDEF/')"
	[[ -n "$ecid" ]] || { user_message 'failed to get ecid'; exit 1 }

	user_message "detected $model on $build, ecid $ecid, preboot $preboot_folder"

	persistent_path="${boot_base}_$ecid"
}

# MARK: boot files (personalized with the onboard IM4M)

# stage sep-firmware.im4p for the pongo stage. Needs $llb_family (set by check_model).
function copy_sep
{
	if [[ -n "$SEP_FILE" ]]
	then
		[[ -s "$SEP_FILE" ]] || { user_message "SEP_FILE not found: $SEP_FILE"; exit 1 }
		user_message "using SEP_FILE: ${SEP_FILE:t}"
		cp "$SEP_FILE" sep-firmware.im4p
	else
		cp "$deps_path/sep-firmware.$llb_family.im4p" sep-firmware.im4p
	fi
}

function decrypt_llb_key
{
	# LLB keys for 17.7.11 / 21H461, from theapplewiki. One key per board family — they are GID-derived
	# and the GID is shared within a family: j120 covers iPad7,1+iPad7,2 (same LLB.j120 in the IPSW),
	# j207 covers iPad7,3+iPad7,4 (same LLB.j207). Verified: each decrypts deps/LLB.$fam.im4p to an
	# `illb` / iBoot payload. (gaster's AES-over-DFU is unreliable on macOS 26 / Darwin 27, so we
	# avoid gaster for AES; its pwn, used for booting, is fine.)
	case "$llb_family" in
		j120) llb_key='8a2245627c3aa3cb44700a678c6df29d6945f10c3ca2af30b458e011d77fd90bdabc7b3c91e50d6dd66a8e44e57780ae' ;;
		j207) llb_key='e424ded65b7f17f49df645a413f8e96e5e9ac86e773d194cfc7bae919e132be6a8d27459337a749736c9230284356142' ;;
		*) user_message "no LLB key for family '$llb_family'"; exit 1 ;;
	esac
	user_message "using published LLB key (21H461, $llb_family family)"

	# sanity-check against the im4p we downloaded
	img4 -i "$deps_path/LLB.$llb_family.im4p" -o .llbcheck -k "$llb_key" > /dev/null 2>&1
	grep -qa iBoot .llbcheck 2> /dev/null || { user_message "published LLB key did not decrypt LLB.$llb_family.im4p"; exit 1 }
	rm -f .llbcheck
}

function build_boot_files
{
	user_message 'building boot files'

	img4 -i "$deps_path/LLB.$llb_family.im4p" -o llb_payload.bin -k "$llb_key" 2> /dev/null
	[[ -s llb_payload.bin ]] || { user_message "failed to decrypt LLB.$llb_family.im4p"; exit 1 }
	iBoot64Patcher llb_payload.bin llb2.bin
	iBootpatch2 -RF -i llb2.bin -o llb3.bin

	# device tree: stock 17 tree of this board + the iPadOS 18 additions from the iPad 7 (J172) 18 tree
	local dt="devicetree.$model.bin"
	img4 -i "$deps_path/DeviceTree.$model.im4p" -o dt17.bin > /dev/null 2>&1 &&
		img4 -i "$deps_path/DeviceTree.j172ap.18.im4p" -o dt18.bin > /dev/null 2>&1 &&
		[[ -s dt17.bin && -s dt18.bin ]] || { user_message 'failed to unpack the device trees'; exit 1 }
	p2tool dt dt17.bin dt18.bin "$dt" > dt_patch.log || { cat dt_patch.log; user_message 'device tree build failed'; exit 1 }
	[[ -s "$dt" ]] || { user_message 'device tree build failed'; exit 1 }

	mkdir -p preboot/usr/standalone/firmware/FUD preboot/System/Library/Caches/com.apple.kernelcaches
	img4 -i "$artifacts_path/kernelcache.im4p" -M im4m -o preboot/System/Library/Caches/com.apple.kernelcaches/kernelcachd
	img4 -i "$dt" -A -T dtre -M im4m -o preboot/usr/standalone/firmware/devicetred.img4
	img4 -i "$deps_path/AVE.im4p" -M im4m -o preboot/usr/standalone/firmware/FUD/EVA.img4
	tar --no-mac-metadata --uid 0 --gid 0 -cf preboot.tar -C preboot .

	# staged here; moved to $persistent_path only once the install is confirmed
	mkdir -p boot_new
	img4 -i llb3.bin -A -T ibss -M im4m -o boot_new/llb.img4
	cp im4m boot_new/im4m
}

# MARK: install

function do_install
{
	find_apfs_names

	user_message 'adding new system volume'

	local before="$(ios_ssh ls /dev | grep -E "^${vol_prefix#/dev/}[0-9]+$" | sort)"
	ios_ssh /sbin/newfs_apfs -A -D -o role=r -v Xystem $physical_store
	sleep 2
	local after="$(ios_ssh ls /dev | grep -E "^${vol_prefix#/dev/}[0-9]+$" | sort)"
	local new_vol="$(comm -13 <(echo "$before") <(echo "$after"))"
	if [[ $(echo "$new_vol" | wc -l) -ne 1 || -z "$new_vol" ]]
	then
		user_message "could not identify the new volume (before: $before / after: $after)"
		exit 1
	fi
	vol_num="${new_vol##*s}"
	user_message "new system volume: /dev/$new_vol (cellular iPads usually get s9)"

	user_message 'mounting volumes'

	ios_ssh /sbin/mount_apfs "$preboot_vol" /mnt6
	ios_ssh /sbin/mount_apfs /dev/$new_vol /mnt8

	# keep 17's cryptex untouched (recoverable); 18's patched dyld reads cryptex1/currend
	user_message 'preparing cryptex1/currend'

	ios_ssh mkdir -p /mnt6/cryptex1/currend
	ios_ssh "cp -a /mnt6/cryptex1/current/apticket.*.im4m /mnt6/cryptex1/currend/"
	ios_ssh "cp -a /mnt6/cryptex1/current/*.root_hash /mnt6/cryptex1/current/*.trustcache /mnt6/cryptex1/currend/"

	user_message 'sending root filesystem (6.4 GB, this is slow)'

	ios_scp_to root.dmg /mnt8/root.dmg

	ios_ssh /sbin/umount /mnt8
	ios_ssh /sbin/umount /mnt6

	user_message 'inverting system volume'

	ios_ssh /System/Library/Filesystems/apfs.fs/apfs_invert -d $physical_store -s $vol_num -n root.dmg

	ios_ssh /sbin/mount_apfs "$preboot_vol" /mnt6
	ios_ssh /sbin/mount_apfs /dev/$new_vol /mnt8

	user_message 'sending cryptexes (3.7 GB, slow)'

	ios_scp_to os.dmg /mnt6/cryptex1/currend/os.dmg
	ios_scp_to app.dmg /mnt6/cryptex1/currend/app.dmg

	user_message 'adding 17 model files and downgrades'

	# wholesale replaces: delete the 18 folders first, so no leftover 18 files remain
	for dir in $replace_dirs
	do
		ios_ssh rm -rf "/mnt8/$dir"
	done

	ios_scp_to j121_overlay.tar /mnt8/j121_overlay.tar
	ios_scp_to system_patch.tar /mnt8/system_patch.tar
	ios_scp_to preboot.tar /mnt8/preboot.tar

	# don't update modification times or existing folders' permissions (as in the iPhone 7 script)
	ios_ssh /usr/bin/tar -xf /mnt8/j121_overlay.tar -C /mnt8 -m --no-overwrite-dir
	ios_ssh /usr/bin/tar -xf /mnt8/system_patch.tar -C /mnt8 -m --no-overwrite-dir
	ios_ssh /usr/bin/tar -xf /mnt8/preboot.tar -C /mnt6/$preboot_folder -m --no-overwrite-dir
	ios_ssh rm /mnt8/j121_overlay.tar /mnt8/system_patch.tar /mnt8/preboot.tar

	# stash staged_system_apps where the data volume won't hide it; rc.d script moves it back at first boot
	ios_ssh mv /mnt8/private/var/staged_system_apps /mnt8/staged_system_apps

	user_message 'pointing palera1n at the new volume'

	ios_ssh /usr/sbin/nvram p1-fakefs-rootdev=disk1s$vol_num
	if ios_ssh_try test -x /usr/bin/snaputil
	then
		ios_ssh /usr/bin/snaputil -c orig-fs /mnt8
	else
		snapshot_pending=1
	fi

	user_message 'disabling iPadOS 17 (kept recoverable as kernelcache.bak)'

	ios_ssh mv /mnt6/$preboot_folder/System/Library/Caches/com.apple.kernelcaches/kernelcache /mnt6/$preboot_folder/System/Library/Caches/com.apple.kernelcaches/kernelcache.bak
	
	if user_prompt_yes_no 'remove iPadOS 17 completely? this reclaims about 8 GB, but any issue with iPadOS 18 will require a full restore.'
	then
		user_message 'wiping original root volume'
		ios_ssh /sbin/newfs_apfs disk1s1
		
		user_message 'removing original cryptexes'
		ios_ssh rm -rf /mnt6/cryptex1/current
	else
		user_message "iPadOS 17 is left intact; you may remove it later using the following commands (in iPadOS 18, e.g. over palera1n's SSH server or a Terminal tweak)"
		user_message '• newfs_apfs disk1s1'
		user_message '• rm -rf /private/preboot/cryptex1/current'
	fi

	user_message 'unmounting volumes'

	ios_ssh /sbin/umount /mnt6
	ios_ssh /sbin/umount /mnt8

	ios_ssh /sbin/reboot
}

# MARK: main

check_and_get_deps

boot_dirs=("$boot_base"_*(N/))
if (( $#boot_dirs )) && user_prompt_yes_no 'boot an already installed iPad?'
then
	user_dfu_helper
	check_model                          # sets $model, $llb_family (for copy_sep)
	dfu_ecid="$(get_dfu_ecid)"
	persistent_path="${boot_base}_$dfu_ecid"

	if [[ ! -e "$persistent_path/llb.img4" ]]
	then
		user_message "no boot files found for this iPad ($dfu_ecid)"
		exit 1
	fi

	copy_sep
	boot_device

	user_message 'all done!'
	exit 0
fi

user_message 'before proceeding, please make sure that'
user_message '• important data is backed up'
user_message '• the iPad is on iPadOS 17.7.11, set up and activated (cellular too)'
user_message '• \e[4mno passcode\e[24m and no Touch ID are set'

check_install_deps
boot_ssh_ramdisk                         # runs check_model (sets $model, $llb_family)
get_boot_info
decrypt_llb_key                          # needs $llb_family
prepare_images
build_rootfs
build_boot_files

if ! user_prompt_yes_no 'ready to install. really do it?'
then
	user_message 'the iPad has not been modified'
	ios_ssh /sbin/reboot
	exit 0
fi

rm -rf "$persistent_path"
mv boot_new "$persistent_path"

do_install

if [[ -n "$snapshot_pending" ]]
then
	user_message 'snaputil was not on the ramdisk: if iPadOS 18 fails, boot 17 rootless'
	user_message '(rename kernelcache.bak back), then: snaputil -c orig-fs /cores/fs/fake'
fi

user_message 'all done! run the script again to boot iPadOS 18'
