# Software Zigbee Router
SLZB-OS app: runs a radio module of the coordinator with the Zigbee **coordinator**
firmware as a Zigbee **router** of another network — no router firmware has to be
flashed. A multi-radio coordinator (MR series, Ultima) can extend the range of the
network another coordinator runs, or a spare radio of yours becomes a router.

- **Radios** — Silicon Labs EFR32 (EFR32MG21 / MG24 / MG26) with the EmberZNet
  NCP coordinator firmware (EZSP 13 or newer), and TI CC2652 / CC2674 with the
  Z-Stack ZNP coordinator firmware.
- **Scan and join** — *Scan Zigbee networks* lists the networks the radio hears
  on the chosen channels (channel, PAN ID, extended PAN ID, whether it lets
  devices join now, signal); *Join* makes the radio a router of the one you
  choose.
- **Leave** — the radio leaves the network (the coordinator removes it) and waits
  for the next join.
- **Status** — the state of the router, the radio and its firmware, the network
  (channel, PAN ID, extended PAN ID, network address, TX power), the end devices
  that joined through the router, its neighbour table with the link quality, the
  messages received and the interview answers, and a log of what happened.
- **Interview** — the app answers the Basic cluster reads of the coordinator:
  manufacturer `SMLIGHT`, model `Software Zigbee Router`, mains powered.

## Requirements
- An ESP32-S3 based coordinator (U series, MRU, Ultima) with SLZB-OS
  **v3.5.0.dev1** or newer.
- A radio in the **Zigbee coordinator** mode (the network socket), not the Zigbee
  Hub, with nothing connected to it (Zigbee2MQTT / ZHA of this radio).
- **Permit join** open on the network the radio has to join.

A radio with **ZeroStack** firmware needs no app: switch it to the *Zigbee Router*
mode on its Mode page. The app tells it when you start it on such a radio.

## Important
- **The first join clears the radio's own network.** A radio that was a
  coordinator loses its PAN, keys and devices; to make it a coordinator again,
  start Zigbee2MQTT / ZHA on it (they form a new network) or flash the coordinator
  firmware again. The app asks before it does so.
- While the router runs the radio is taken from its Zigbee socket.
- Turn on **Start on boot** on the app card: after a restart of the device the
  radio is back in its network only with the app running. An EFR32 radio stays in
  the network without the app (its link to the coordinator's UART fails after
  about 10 s, its Zigbee stack keeps routing), but nobody answers the
  coordinator's checks then and it may show the router offline.
- **Stop router** gives the radio back to its Zigbee socket; the radio stays in the
  network until it restarts.
- A firmware update of the radio pauses the router; it starts again when the
  update is over.

## How it works
The Berry backend (`app.be`) takes the radio with `ZB.suspend()` and talks to it
over its UART (`ZB.writeBytes()` / `ZB.readBytes()`):

- **EFR32** — the module `ember.be`: ASH framing (CRC-CCITT, byte stuffing, data
  randomization, frame numbers, ACK / NAK, retransmission) and the EZSP commands.
  The stack is set up as a router (`setConfigurationValue`, `addEndpoint`), a saved
  network is started with `networkInit`; the scan is an active scan
  (`startScan`); a join is `setInitialSecurityState` with the Zigbee Alliance
  link key, `joinNetwork` as a router and `updateTcLinkKey` (Zigbee 3.0 link key
  from the trust center). The neighbour table: `neighborCount` / `getNeighbor`.
- **TI** — the module `znp.be`: Z-Stack Monitor and Test (MT) frames. The scan is
  `ZDO_NWK_DISCOVERY_REQ`. A join sets the radio up as a router in its NV (logical
  type, the chosen network's channel and extended PAN ID, network key from the
  trust center) and joins with BDB network steering
  (`APP_CNF_BDB_START_COMMISSIONING`); a saved network comes back with
  `ZDO_STARTUP_FROM_APP`. Leave: `ZDO_MGMT_LEAVE_REQ` to itself. The neighbour
  table: `Mgmt_Lqi_req` to itself.

The modules are the ones of the
[zigbee_router examples](https://github.com/smlight-tech/slzb-os-scripts/tree/main/examples/zigbee_router)
of slzb-os-scripts; a version built into SLZB-OS is used first. Settings are kept
in `/beapps/zb_router/config.json`.

## Files
| File | Purpose |
|------|---------|
| `meta.json` | App manifest (`folder: zb_router`, no extra permissions needed) |
| `app.be` | Berry backend: the router of each radio type, the page's commands |
| `ember.be` | Module `ember`: EZSP over ASH (EFR32 radios) |
| `znp.be` | Module `znp`: Z-Stack MT (TI radios) |
| `ui.html` | The app page: radio, status, networks nearby (scan / join), leave, neighbours, log |
| `icon.png` | Card icon for the Apps list |

## Install
Install from **Apps → APPS repository** in the coordinator web UI, or with
**Apps → Local APP installer** and the archive from `dist/zb_router.zip`.
The files are extracted to `/beapps/zb_router/` on the device.
