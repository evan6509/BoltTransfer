# BoltTransfer

A native SwiftUI utility for copying files and folders between two Macs over a direct wired link. This development build targets Apple Silicon and macOS 14 or later. It needs no account or cloud service.

## Run it

1. Download `BoltTransfer.zip` from [Releases](https://github.com/evan6509/BoltTransfer/releases) or build from source below if there is no release yet. Extract the ZIP and open BoltTransfer on both Macs. These builds are ad-hoc signed for local testing. If the second Mac blocks the build, build from source there with Xcode installed.
2. Connect both Macs with a certified Thunderbolt cable. Check **System Settings → Network → Thunderbolt Bridge** on both computers. See [Apple’s guide to IP over Thunderbolt](https://support.apple.com/guide/mac-help/mchld53dd2f5/mac). Allow Local Network access and incoming connections when prompted. Setup shows the active interface or connection guidance.
3. On the sender, drop files or folders into **Send** or use **Choose Files**. Choose the other Mac and click **Send**. The recipient can be on any tab with incoming requests enabled.
4. Compare all eight pairing digits directly on both screens. Only confirm if the codes match and you recognize the other Mac. Device names alone do not establish identity. The receiver reviews the list and chooses a folder. The app never opens received files automatically.
5. Wait for **Transfer Verified**. Use **Show in Finder** on the receiver. A batch of several top-level items is published together inside a new **BoltTransfer Files** folder. Name collisions get a numeric suffix.

Thunderbolt is the default at launch. For optional Ethernet, explicitly select **Ethernet** in Setup on both Macs. The first available wired adapter is used in that mode. There is no automatic switch to Wi-Fi. Turn off incoming requests in **Receive** to decline new connections. This setting resets on relaunch.

## Interruption and resume

Cancel on either Mac or reconnect after a disconnect. Resend the same unchanged selection and choose the same destination folder. Pairing and approval are required again. The receiver announces the saved length of each partial file and the sender rehashes its prefix before continuing. If a SHA-256 digest differs, that partial is reset and the next attempt resends it. Originals remain on the sender.

Version 1 sends no progress messages while hashing. When waiting for a resumed transfer to start, a file to verify or the receiver to recheck files before publication, BoltTransfer allows 15 minutes to 24 hours based on the bytes to hash at 32 MiB/s. You can still cancel on either Mac. Update both Macs for long transfers because older builds still time out after 15 minutes of silence.

Incomplete transfers normally use a hidden `.bolttransfer-<id>.partial` directory in the selected destination. Older receivers could mistake a child whose name starts with a combining mark for a second top-level item. When this changes the layout of a single folder, the updated receiver starts fresh in `.bolttransfer-<id>-unicode.partial` and resumes there on later retries. The original partial stays untouched and continues to use disk space, even after the new transfer succeeds.

Use Command-Shift-Period in Finder to see hidden items. While the app is idle, remove only partial directories you have checked and no longer need. Clearing history does not delete files or partials. The last 100 completed transfers and tests are stored locally in app preferences, including device names and received paths.

## Build and check

Open `Package.swift` in Xcode, or run these commands in this folder on a Mac with Xcode 27.

```sh
swift test
Scripts/build-app.sh
open dist/BoltTransfer.app
```

Use the bundle to test Local Network permissions. The build script generates the icon, signs in a temporary directory, verifies the clean bundle, then creates the ZIP and local app. Some synced folders add Finder metadata after copying. Use the ZIP for the second Mac. No external Swift packages are required.

The default tests use a loopback-only listener, temporary files and a 512 MiB streaming case. For an additional large-offset test with about 9 GiB of free temporary disk space, run the following after `swift test`.

```sh
BOLT_STRESS=1 /usr/bin/time -l xcrun xctest -XCTest BoltTransferTests.TransferTests/testLargeStream .build/debug/BoltTransferTests.xctest
```

## Development and releases

Use `codex/development` for ongoing work and open a pull request into `main` to release it. The macOS CI workflow runs the tests, packages the app, checks its signature and Apple Silicon executable, and verifies the ZIP checksum on pushes and pull requests to either branch.

Each pull request merged into `main` triggers the release workflow for that exact commit. It repeats the checks and publishes a GitHub release with `BoltTransfer.zip`, `BoltTransfer.zip.sha256` and generated notes. Closing an unmerged PR or pushing directly does not publish a release. To verify a download, place both assets in the same folder and run `shasum -a 256 -c BoltTransfer.zip.sha256`.

The initial version is `v0.1.0`. Each new merge increments the highest stable tag’s patch number. Increase `CFBundleShortVersionString` in `Resources/Info.plist` to start a higher minor or major series. Reruns reuse the version already tagged at the merged commit. Release builds write that version into the packaged Info.plist before signing.

If a run fails before tagging and a later commit containing that merge gets a stable `vX.Y.Z` tag, the release workflow refuses to package or publish the older merge and names the superseding tag. Even when a retry reuses the original ZIP and version, the publish job checks fresh Git history and leaves any draft for the superseded merge untouched. Retry the tagged merge if needed. Avoid rerunning superseded workflows that predate this check. PR CI and local builds can still package older revisions.

## Implementation and limits

- Discovery reads SystemConfiguration bridge membership and checks each member’s I/O Registry parent for Thunderbolt IP hardware. It uses the bridge’s live link state and scoped IPv4 or IPv6 address so a direct link works even when the default network path lists only Wi-Fi. Network.framework browsing, listening and connections require the chosen interface. Local Bonjour advertisements contain a launch ID, display name, version and supported mode. Unsupported bridge hardware or configurations fail closed.
- Each TLS 1.3 session uses a temporary P-256 server identity. The client accepts the ephemeral certificate and both operators authenticate the session by comparing a code derived from the TLS exporter. The pairing gate precedes the file manifest. No permanent device trust is stored. The protocol has not had an independent security audit.
- Version 1 frames carry two magic bytes, a version byte, a type byte and a big-endian 32-bit payload length. Control messages use JSON or fixed binary values. Files stream in blocks up to 2 MiB with send backpressure. A session worker performs disk operations off the main thread. The receiver checks free space, requests block preallocation where supported, synchronizes each file, rereads it for SHA-256 and publishes the completed selection with an exclusive rename.
- One transfer at a time. Up to 50,000 entries, 64 path components and an 8 MiB encoded offer. Transfer regular files and folders only. Hidden children are included. Symlinks and special files are rejected. Contents and folder structure are copied. Permissions, extended attributes, resource forks, original timestamps and hard-link relationships are not preserved. Use a local APFS destination for initial testing.
- Standard TCP/TLS is the only advertised data path. RDMA needs separate data protection, eligible hardware and review before it can be enabled. No RDMA or multi-stream file transport is included. The app is not notarized. No license has been selected.

## Measure on two Macs

**Link Test** sends 1 GiB in the chosen direction over a single encrypted stream, without disk I/O. Repeat from the other Mac. Transfer history shows the payload rate and elapsed transfer time including final verification, excluding discovery and approval. Rates use decimal MB/s and GB/s.

For resumed transfers the payload rate counts only newly sent bytes. The receiver times the wait for the first new block. Version 1 does not signal when the sender finishes hashing the saved prefix, so that wait can include hashing time and lower the receiver’s reported rate.

For a raw baseline with `iperf3` installed on each Mac, run `Scripts/benchmark.sh server` on one and `Scripts/benchmark.sh client <bridge-IPv4>` on the other using the server’s printed address. This optional diagnostic requires a Thunderbolt IPv4 address and an English network port label. Stop the server with Control-C. The script checks the route and compares one and four TCP streams in both directions. The app itself requires no IP entry.

For hardware acceptance, record the cable, both Mac models, macOS versions and free space. Compare the following in each direction, with Wi-Fi still enabled.

| Test | Record |
| --- | --- |
| iperf3, one and four streams | Sustained throughput over repeated runs |
| Link Test | Encrypted rate and elapsed time |
| Local disk, Finder SMB and LocalSend over the wired route | Read/write rate and copy times |
| BoltTransfer with a real 64 GB video | Payload rate, total time through verification, CPU, memory and SSD usage |
| Integrity | Compare the output of `shasum -a 256` on both files |
| Cable removal and reconnect | Transfer stops, no Wi-Fi continuation, same selection resumes and verifies |
| Storage and consent | Denied request, full test volume, duplicate names, nested folders and multiple files |

Local loopback results do not measure cable speed. No two-Mac performance numbers are claimed.
