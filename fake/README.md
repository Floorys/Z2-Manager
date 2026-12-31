# Fake payloads

These files are desynchronization payloads, not live requests or certificates.

## TLS ClientHello

The labeled `tls_clienthello_*.bin` files have SNI matching their filenames:

| Alias | SNI |
|---|---|
| `tls_google` | `www.google.com` |
| `tls_vk` | `vk.com` |
| `tls_sber` | `sberbank.ru` |
| `tls_gos` | `gosuslugi.ru` |
| additional bundled payloads | `www.onetrust.com`, `max.ru` |

The Google, VK, Sberbank and Gosuslugi files are **SNI-adjusted versions of the
previously bundled ClientHello captures**, not independently captured handshakes
from those services. Their TLS record, handshake, extension and SNI lengths were
updated together. Previously the Google file contained `www.onetrust.com`, and
the VK/Sberbank/Gosuslugi files were identical copies with `max.ru` SNI.

`tests/check-blobs.cjs` checks the lengths, SNI labels and distinct hashes.
Its optional `--repair` mode can reapply the documented SNI corrections offline.

## WireGuard

`wireguard_initiation.bin` is the upstream zapret2 capture of a 148-byte
WireGuard handshake initiation (type 1, reserved zero). It is used as the fake
payload for the VPN preset. A zero blob is *not* a valid handshake: signature
based DPI sees a short unknown UDP packet and ignores it.

## QUIC

`quic_initial_generic.bin` is the unchanged, common QUIC Initial previously
shipped under four names: Google, VK, 4pda and dbankcloud. Those four files were
byte-for-byte identical. Strategies now use **one alias, `quic_generic`**, without
pretending there are four service-specific captures. The checker validates its
long header and minimum size; it does not authenticate or decrypt the capture.

The additional legacy `4pda.bin`, `max.bin` and `t2.bin` payloads are retained for
compatibility, but the current catalog and generator do not reference them.
Existing installed copies of old QUIC filenames are not automatically deleted:
they may still be referenced by a user's own configuration.

## Flowseal 2.0 pack

Files named `flowseal_*.bin` are the original byte-for-byte blobs from
[Flowseal/zapret-discord-youtube](https://github.com/Flowseal/zapret-discord-youtube)
2.0.0 (source commit `71c60a9`). The WireGuard menu also uses
`flowseal_quic_initial_www_google_com.bin` for option 5.
The prefix keeps them separate from Z2-Manager's own payloads; in particular,
`tls_clienthello_www_google_com.bin` here is the SNI-adjusted Z2-Manager copy,
while `flowseal_tls_clienthello_www_google_com.bin` is Flowseal's unmodified file.
This includes the Flowseal GameFilter payload `flowseal_ACTIVE_GAME_UDP.bin` and
the renamed `flowseal_quic_initial_4pda_to.bin`. Flowseal's payloads are covered
by the MIT license in `NOTICE`.
