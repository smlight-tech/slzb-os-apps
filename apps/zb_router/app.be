# Software Zigbee Router - Berry backend.
#
# Runs a radio module with the Zigbee coordinator firmware as a Zigbee router of another network, without flashing the
# router firmware:
#   - Silicon Labs EFR32 radios with the EmberZNet NCP firmware (EZSP): module ember.be, an active scan lists the networks
#     around, the router joins the chosen one with joinNetwork, the app keeps the EZSP link running (the radio stops
#     talking about 10 s without the host);
#   - TI CC2652 / CC2674 radios with the Z-Stack ZNP firmware (MT): module znp.be, ZDO_NWK_DISCOVERY_REQ lists the
#     networks, the radio is set up as a router in its NV (the chosen network's extended PAN ID and channel) and joins it
#     with BDB network steering.
# ZeroStack radios are not driven: their router is a mode of the radio (the radio's Mode page in SLZB-OS).
#
# The radio is taken from its Zigbee socket with ZB.suspend() while the router runs. The app answers the Basic cluster
# reads of the coordinator's interview; the routing itself runs in the radio.
#
# page -> backend (BeApp.sendMessage, a JSON string {"cmd": ...}):
#   status | start | stop | scan | join {"extPan","panId","channel"} (a network of the last scan) | leave | refresh
#   settings {"chip"?, "channels"?, "txPower"?}
# backend -> page (BEAPP.send, a JSON string):
#   {"type":"status", ...}   {"type":"log","ago","level","text"}   {"type":"logs","list":[[ago, level, text], ...]}

import BEAPP
import SLZB
import ZB
import FS
import json
import string

var APP_VER = "1.0.0"
var CFG_FILE = "/beapps/zb_router/config.json"
var STATUS_MS = 1000           # the status to an open page
var IDLE_MS = 50               # the page is served at most this often while a step waits for the radio
var CHECK_MS = 60000           # a router in a network asks its radio for its state
var RETRY_MS = 30000           # a radio that failed is tried again after this
var WAIT_MS = 5000             # a busy radio is asked again after this
var LOG_MAX = 60               # log lines kept for the page
var MANUFACTURER = "SMLIGHT"
var MODEL = "Software Zigbee Router"
var ALL_CHANNELS = 0x07FFF800  # channels 11..26: bit n = channel n

var ch = BEAPP.claim()
if ch == 0
  SLZB.log("[Software Zigbee Router] no free app channel")
  return
end
BEAPP.setLogSize(4096)

# the protocol modules: built into SLZB-OS, otherwise the files of this app
var ember = nil
var znp = nil
var modErr = []
try
  import ember as em
  ember = em
except 'import_error' as e, m
  modErr.push("ember: " .. str(m))
end
try
  import znp as zm
  znp = zm
except 'import_error' as e, m
  modErr.push("znp: " .. str(m))
end

var app = nil                  # the App, made at the end
var cfg = {"chip": 0, "enabled": false, "channels": ALL_CHANNELS, "txPower": 20}
var stats = {"msgs": 0, "basic": 0, "lastRx": nil, "restarts": 0}

# ---------------------------------------------------------------- Basic cluster

def zstr(s)
  var b = bytes()
  b.add(size(s), 1)
  return b + bytes().fromstring(s)
end

# attribute -> [ZCL type, value]
var BASIC = {
  0x0000: [0x20, bytes("03")],                  # ZCL version
  0x0001: [0x20, bytes("01")],                  # application version
  0x0003: [0x20, bytes("01")],                  # hardware version
  0x0004: [0x42, zstr(MANUFACTURER)],
  0x0005: [0x42, zstr(MODEL)],
  0x0007: [0x30, bytes("01")],                  # power source: mains (single phase)
  0x4000: [0x42, zstr("zb_router " .. APP_VER)],  # software build
}

# the answer to a Read Attributes of the Basic cluster (the ZCL frame zcl), nil for any other frame
def basicReply(zcl)
  if size(zcl) < 3 return nil end
  if (zcl[0] & 0x07) != 0 || zcl[2] != 0x00 return nil end    # a global, not manufacturer specific Read Attributes only

  var z = bytes()
  z.add(0x18, 1)                                # global, server to client, no default response
  z.add(zcl[1], 1)                              # sequence number of the request
  z.add(0x01, 1)                                # Read Attributes Response

  var i = 3
  while i + 1 < size(zcl)
    var id = zcl.get(i, 2)
    var a = BASIC.find(id)
    z.add(id, 2)
    if a == nil
      z.add(0x86, 1)                            # UNSUPPORTED_ATTRIBUTE
    else
      z.add(0x00, 1)
      z.add(a[0], 1)
      z = z + a[1]
    end
    i += 2
  end
  return z
end

# 8 bytes low byte first -> "00124b0001abcdef" as zigbee2mqtt shows it
def hexBe(b)
  if b == nil return nil end
  return b.copy().reverse().tohex()
end

# the networks of a scan (one entry per beacon), one entry per network - the open state and the best signal of its
# routers -, the best heard first
def networkList(found)
  var nets = []
  for n: found
    var known = nil
    for k: nets
      if k["extPanId"] == n["extPanId"] && k["panId"] == n["panId"] && k["channel"] == n["channel"] known = k end
    end
    if known == nil
      nets.push(n)
    else                                          # another router of the same network
      if n["lqi"] > known["lqi"]
        known["lqi"] = n["lqi"]
        known["rssi"] = n.find("rssi")
      end
      known["open"] = known["open"] || n["open"]
    end
  end

  for i: 1 .. size(nets) - 1
    var j = i
    while j > 0 && nets[j]["lqi"] > nets[j - 1]["lqi"]
      var t = nets[j]
      nets[j] = nets[j - 1]
      nets[j - 1] = t
      j -= 1
    end
  end
  return nets
end

# the radio answers the runtime query of ZeroStack (a command Z-Stack and EZSP firmware do not have)
def isZeroStack(chip)
  if znp == nil return false end
  var z = znp.Znp(chip)
  z.flush()
  return z.cmd(0x21, 0x7F, nil, 1000) != nil
end

# ---------------------------------------------------------------- EFR32: EZSP

class EzspRouter
  var chip, e, state, msg, fw, ieee, nwk, nets, netsAt, neigh, neighAt, children, joinedAt, checkedAt
  var foreign            # the radio has a network saved that is not a router's (its coordinator network): left on a join
  var secured            # the keys of a joining node are set since the last join
  var unsupported        # this radio cannot run the router: not tried again

  static LINK_KEY = bytes("5A6967426565416C6C69616E63653039")   # "ZigBeeAlliance09": the key a joining node starts with

  def init(chip)
    self.chip = chip
    self.e = ember.Ember(chip)
    self.e.idle = def () app.idle() end
    self.state = "starting"
    self.nets = []
    self.checkedAt = 0
  end

  def kind() return "ezsp" end

  # true when st is OK; the reason in msg otherwise
  def ok(what, st)
    if st == self.e.OK return true end
    self.msg = format("%s failed (%s)", what, st == nil ? str(self.e.error) : format("status 0x%X", st))
    return false
  end

  # what the radio forgets with every start of its firmware: the stack settings and endpoint 1
  def setup()
    var e = self.e
    return self.ok("stack profile", e.setConfig(0x0C, 2))                    # Zigbee PRO
        && self.ok("security level", e.setConfig(0x0D, 5))
        && self.ok("children", e.setConfig(0x11, 32))                        # end devices this router takes
        # Home Automation, range extender, in: Basic + Identify
        && self.ok("endpoint", e.addEndpoint(1, 0x0104, 0x0008, [0x0000, 0x0003], []))
  end

  # the link up and what the radio is: true with state joined / nonet / coordinator, false with msg
  def open()
    var e = self.e
    self.secured = false
    self.foreign = false
    self.nwk = nil
    self.neigh = nil
    self.children = nil

    if !e.start()
      if e.ver != nil
        self.unsupported = true                  # it answered: a firmware too old
        self.msg = str(e.error) .. ": update the radio's Zigbee coordinator firmware"
      elif isZeroStack(self.chip)
        self.unsupported = true
        self.msg = "this radio runs ZeroStack: switch it to the Zigbee Router mode on its Mode page instead (no app needed)"
      else
        self.msg = "the radio does not talk EZSP (" .. str(e.error) .. "): the Zigbee coordinator (EmberZNet NCP) firmware is needed"
      end
      return false
    end

    self.fw = format("EZSP %d, EmberZNet %X.%X.%X", e.ver, (e.stack >> 12) & 0x0F, (e.stack >> 8) & 0x0F, (e.stack >> 4) & 0x0F)
    self.ieee = hexBe(e.eui64())
    if !self.setup() return false end

    var st = e.networkInit()
    if st == e.NOT_JOINED
      self.state = "nonet"
      return true
    end
    if st != e.OK return self.ok("network start", st) end

    var up = e.waitStackStatus(10000) == e.NETWORK_UP
    var np = up ? e.networkParameters() : nil
    if np != nil && np["nodeType"] == e.ROUTER
      self.joined(np)
      return true
    end

    # a network of another role (the radio was a coordinator): stopped again, left only when the user joins another one
    self.foreign = true
    if !e.start()
      self.msg = "the radio did not restart (" .. str(e.error) .. ")"
      return false
    end
    if !self.setup() return false end
    self.state = "coordinator"
    return true
  end

  def joined(np)
    var e = self.e
    self.nwk = {"channel": np["channel"], "panId": np["panId"], "extPanId": hexBe(np["extPanId"]),
                "short": e.nodeId(), "txPower": np["txPower"]}
    self.state = "joined"
    self.msg = nil
    self.joinedAt = SLZB.millis()
    self.checkedAt = 0                            # children and neighbours read at the next step
  end

  # before a join: a network of the radio's own is left, the keys of a joining node set. False with msg
  def prepare()
    var e = self.e

    if self.foreign
      app.log("info", "leaving the radio's own network")
      var st = e.networkInit()
      if st == e.OK
        e.waitStackStatus(10000)
        if !self.ok("leave", e.leaveNetwork()) return false end
        if e.waitFor(e.STACK_STATUS_HANDLER, 10000) == nil
          self.msg = "the radio did not leave its network"
          return false
        end
      elif st != e.NOT_JOINED
        return self.ok("network start", st)
      end
      self.foreign = false
    end

    if !self.secured
      # the trust center's global link key, we have it, the network key has to come encrypted with it; frame counters kept
      if !self.ok("security state", e.setInitialSecurityState(0x1904, self.LINK_KEY)) return false end
      if !self.ok("security options", e.setExtendedSecurityBitmask(0x0030)) return false end
      self.secured = true
    end
    return true
  end

  # the networks of the channels mask, one entry per network, the best heard first: self.nets; nil with msg
  def scan(mask)
    var found = self.e.scan(mask, 3)
    if found == nil
      self.msg = "the scan failed (" .. str(self.e.error) .. ")"
      return nil
    end
    self.nets = networkList(found)
    self.netsAt = SLZB.millis()
    return self.nets
  end
  # joins the network n (an entry of scan()), its own network left first: true when the radio is in it, false with msg
  def joinNet(n)
    return self.prepare() && self.join(n)
  end

  # joins the network n (an entry of scan()): true when the radio is in it
  def join(n)
    var e = self.e
    self.state = "joining"
    app.log("info", format("joining PAN 0x%04X on channel %d", n["panId"], n["channel"]))
    self.secured = false                          # a join uses the keys up, a failed one too

    var st = e.joinNetwork(e.ROUTER, n, cfg["txPower"])
    if !self.ok("join", st)
      self.state = "nonet"
      return false
    end

    st = e.waitStackStatus(30000)
    if st != e.NETWORK_UP
      self.msg = st == nil ? "the network did not answer the join" : format("the network did not let the radio in (status 0x%X)", st)
      self.state = "nonet"
      return false
    end

    # Zigbee 3.0: a link key of this node's own from the trust center. A trust center that asks for it removes a node
    # that does not get one
    var keyNote = nil
    if e.updateTcLinkKey(3) == e.OK
      var k = e.waitFor(e.ZIGBEE_KEY_ESTABLISHMENT_HANDLER, 20000)
      var ks = k != nil && size(k) >= 9 ? k[8] : nil
      if ks == 0x03                               # the key came: its check follows
        k = e.waitFor(e.ZIGBEE_KEY_ESTABLISHMENT_HANDLER, 20000)
        ks = k != nil && size(k) >= 9 ? k[8] : ks
      end
      if ks == 0x65 || ks == 0x03
        keyNote = "link key from the trust center received"
      elif ks == 0x1E
        keyNote = "the trust center is older than Zigbee 3.0: no link key of its own"
      else
        keyNote = ks == nil ? "no answer to the link key request" : format("link key request failed (status 0x%02X)", ks)
      end
    else
      keyNote = "the link key request was refused"
    end
    app.log("info", keyNote)

    var np = e.networkParameters()
    self.joined(np != nil ? np : {"channel": n["channel"], "panId": n["panId"], "extPanId": n["extPanId"], "txPower": cfg["txPower"]})
    return true
  end

  # leaves the network: true, false with msg
  def leave()
    var e = self.e
    self.state = "leaving"
    if !self.ok("leave", e.leaveNetwork())
      self.state = e.networkState() == e.JOINED ? "joined" : "nonet"
      return false
    end
    e.waitStackStatus(10000)
    self.nwk = nil
    self.neigh = nil
    self.children = nil
    self.secured = false
    self.state = "nonet"
    self.msg = nil
    return true
  end

  # serves the radio for ms: messages for the node, stack states, end devices. False: the link is lost (open() again)
  def service(ms)
    var e = self.e
    var t = SLZB.millis()
    while !e.failed
      var left = ms - (SLZB.millis() - t)
      if left <= 0 break end
      var cb = e.poll(left)
      if cb != nil self.handle(cb) end
    end
    if e.failed self.msg = e.error end
    return !e.failed
  end

  def handle(cb)
    var e = self.e
    var id = cb[0]

    if id == e.INCOMING_MESSAGE_HANDLER
      var m = e.incoming(cb[1])
      if m == nil return end
      stats["msgs"] += 1
      stats["lastRx"] = SLZB.millis()
      if m["profile"] != 0x0000 && m["cluster"] == 0x0000 && m["dstEp"] == 1
        var r = basicReply(m["data"])
        if r != nil && e.sendUnicast(m["sender"], m["profile"], 0x0000, 1, m["srcEp"], r) == e.OK
          stats["basic"] += 1
        end
      end

    elif id == e.STACK_STATUS_HANDLER
      var st = e.status(cb[1])
      if st == e.NETWORK_DOWN && self.state == "joined"
        app.log("info", "the radio left the network (the coordinator removed it?)")
        self.nwk = nil
        self.neigh = nil
        self.children = nil
        self.secured = false
        self.state = "nonet"
      elif st == e.NETWORK_UP && self.state == "nonet"
        var np = e.networkParameters()
        if np != nil && np["nodeType"] == e.ROUTER
          self.joined(np)
          app.log("info", "the radio is back in the network")
        end
      end

    elif id == e.CHILD_JOIN_HANDLER
      var c = e.childJoin(cb[1])
      if c != nil
        app.log("info", format("end device 0x%04X (%s) %s", c["short"], hexBe(c["ieee"]), c["joining"] ? "joined through this router" : "left this router"))
        self.checkedAt = 0
      end
    end
  end

  # a router in a network: its state, children and neighbours. False: the link is lost
  def check()
    var e = self.e
    self.checkedAt = SLZB.millis()
    if self.state != "joined" return !e.failed end

    var s = e.networkState()
    if s != nil && s != e.JOINED
      app.log("info", format("the radio is in no network any more (state %d)", s))
      self.nwk = nil
      self.neigh = nil
      self.state = "nonet"
      return !e.failed
    end
    self.children = e.childCount()
    var n = e.neighbors()
    if n != nil
      self.neigh = n
      self.neighAt = SLZB.millis()
    end
    return !e.failed
  end

  # neighbours for the page
  def neighborList()
    if self.neigh == nil return nil end
    var out = []
    for n: self.neigh
      out.push({"short": n["short"], "ieee": hexBe(n["ieee"]), "lqi": n["lqi"], "inCost": n["inCost"],
                "outCost": n["outCost"], "age": n["age"]})
    end
    return out
  end
end

# ---------------------------------------------------------------- TI: Z-Stack ZNP (MT)

class ZnpRouter
  var chip, z, state, msg, fw, ieee, nwk, nets, netsAt, neigh, neighAt, children, joinedAt, checkedAt
  var router             # the radio is set up as a router (its NV logical type)
  var unsupported        # this radio cannot run the router: not tried again
  var tsn

  static DEV_ROUTER = 7

  # NV items
  static NV_STARTUP_OPTION = 0x0003
  static NV_APS_USE_EXT_PANID = 0x0047
  static NV_BDB_NODE_IS_ON_A_NETWORK = 0x0055
  static NV_PRECFGKEYS_ENABLE = 0x0063
  static NV_PANID = 0x0083
  static NV_CHANLIST = 0x0084
  static NV_LOGICAL_TYPE = 0x0087

  def init(chip)
    self.chip = chip
    self.z = znp.Znp(chip)
    self.z.idle = def () app.idle() end
    self.state = "starting"
    self.tsn = 0
    self.nets = []
    self.checkedAt = 0
  end

  def kind() return "znp" end

  def nvWrite(id, value)
    var st = self.z.nvWrite(id, value)
    if st == 0 return true end
    self.msg = format("NV item 0x%04X not written (%s)", id, st == nil ? "no answer" : str(st))
    return false
  end

  # role router from scratch: the network state and the configuration cleared, the router settings written
  def configure(mask, extPan)
    var z = self.z
    if !self.nvWrite(self.NV_STARTUP_OPTION, bytes("03")) return false end   # clear state + config at the next start
    if !z.reset()
      self.msg = "the radio did not restart"
      return false
    end

    var ch = bytes()
    ch.add(mask, 4)

    if !self.nvWrite(self.NV_LOGICAL_TYPE, bytes("01")) return false end
    if !self.nvWrite(self.NV_PANID, bytes("FFFF")) return false end           # any PAN
    if !self.nvWrite(self.NV_APS_USE_EXT_PANID, extPan != nil ? extPan : bytes("0000000000000000")) return false end
    if !self.nvWrite(self.NV_PRECFGKEYS_ENABLE, bytes("00")) return false end # network key from the trust center
    if !self.nvWrite(self.NV_CHANLIST, ch) return false end

    if !z.reset()                                                             # the logical type is read at the start
      self.msg = "the radio did not restart"
      return false
    end
    self.router = true
    return true
  end

  # what the radio forgets with every restart: the channels of network steering and endpoint 1
  def setup(mask)
    var z = self.z
    var p = bytes("01")                           # APP_CNF_BDB_SET_CHANNEL: primary = mask, secondary none
    p.add(mask, 4)
    var s = bytes("00")
    s.add(0, 4)
    if z.cmd(0x2F, 0x08, p, 1000) == nil || z.cmd(0x2F, 0x08, s, 1000) == nil
      self.msg = "the radio did not take the channels"
      return false
    end

    # Home Automation, range extender, in: Basic + Identify
    var st = z.afRegister(1, 0x0104, 0x0008, [0x0000, 0x0003], [])
    if st != 0 && st != 0xB8                      # 0xB8: registered before
      self.msg = "endpoint not registered (" .. (st == nil ? "no answer" : str(st)) .. ")"
      return false
    end
    return true
  end

  # ZDO_STATE_CHANGE_IND DEV_ROUTER within timeout_ms; other frames are kept. False with msg
  def waitRouter(timeout_ms)
    var z = self.z
    var t = SLZB.millis()
    var others = []
    var up = false

    while SLZB.millis() - t < timeout_ms && !app.cancelReq
      var f = z.poll(1000)
      if f == nil continue end

      if f[0] == 0x45 && f[1] == 0xC0 && size(f[2]) >= 1      # ZDO_STATE_CHANGE_IND
        if f[2][0] == self.DEV_ROUTER
          up = true
          break
        end
      elif f[0] == 0x4F && f[1] == 0x80 && size(f[2]) >= 2    # APP_CNF_BDB_COMMISSIONING_NOTIFICATION: status, mode
        # network steering (mode 1) ended without success: 2 no open network, 7 trust center link key exchange failed
        if f[2][1] == 1 && f[2][0] >= 2
          self.msg = format("no network let the radio in (network steering status %d)", f[2][0])
          break
        end
      else
        others.push(f)
      end
    end

    for f: others z.keep(f) end
    if !up && self.msg == nil self.msg = "no network let the radio in" end
    return up
  end

  # the radio running and what it is: true with state joined / nonet / coordinator, false with msg
  def open()
    var z = self.z
    self.nwk = nil
    self.neigh = nil
    self.children = nil
    self.msg = nil
    z.flush()

    if !z.ping()
      self.msg = "the radio does not answer MT commands: the Z-Stack coordinator (ZNP) firmware is needed"
      return false
    end
    if z.cmd(0x21, 0x7F, nil, 1000) != nil        # the runtime query of ZeroStack
      self.unsupported = true
      self.msg = "this radio runs ZeroStack: switch it to the Zigbee Router mode on its Mode page instead (no app needed)"
      return false
    end

    var v = z.version()
    self.fw = v != nil ? format("Z-Stack ZNP %d.%d.%d", v["major"], v["minor"], v["patch"]) : "Z-Stack ZNP"

    var info = z.deviceInfo()
    if info == nil
      self.msg = "the radio does not answer UTIL_GET_DEVICE_INFO"
      return false
    end
    self.ieee = hexBe(info["ieee"])
    if !(info["types"] & 0x02)
      self.unsupported = true
      self.msg = "this radio firmware has no router role compiled in: flash the router firmware instead"
      return false
    end

    var lt = z.nvRead(self.NV_LOGICAL_TYPE)
    self.router = lt != nil && lt[0] == 1
    if !self.router                               # a coordinator: left alone until the user joins a network
      self.state = "coordinator"
      return true
    end
    if !self.setup(cfg["channels"]) return false end

    if info["state"] == self.DEV_ROUTER           # it ran on while the app was stopped
      self.joined()
      return true
    end

    var onNwk = z.nvRead(self.NV_BDB_NODE_IS_ON_A_NETWORK)
    if onNwk != nil && onNwk[0] == 1
      var r = z.cmd(0x25, 0x40, bytes("6400"), 5000)   # ZDO_STARTUP_FROM_APP, 100 ms: the network kept in NV
      var up = z.status(r) == 0 && self.waitRouter(30000)
      if !up                                      # the state too: its change may have been missed
        info = z.deviceInfo()
        up = info != nil && info["state"] == self.DEV_ROUTER
      end
      if up
        self.joined()
        return true
      end
      # a radio that still counts itself in a network does not join another one: it would open that network for
      # joining. A join sets the radio up anew
      self.state = "nonet"
      self.msg = "the saved network did not come back: joining a network clears it"
      return true
    end

    self.state = "nonet"
    self.msg = nil
    return true
  end

  def joined()
    var z = self.z
    var info = z.deviceInfo()
    var x = z.extNwkInfo()
    self.nwk = {"short": info != nil ? info["short"] : (x != nil ? x["short"] : nil),
                "channel": x != nil ? x["channel"] : nil, "panId": x != nil ? x["panId"] : nil,
                "extPanId": x != nil ? hexBe(x["extPanId"]) : nil}
    self.children = info != nil ? info["children"] : nil
    self.state = "joined"
    self.msg = nil
    self.joinedAt = SLZB.millis()
    self.checkedAt = 0
  end

  # the networks of the channels mask, one entry per network, the best heard first: self.nets; nil with msg
  def scan(mask)
    var found = self.z.nwkDiscovery(mask, 3, 20000)
    if found == nil
      self.msg = "the scan failed (the radio refused it or did not end it)"
      return nil
    end
    self.nets = networkList(found)
    self.netsAt = SLZB.millis()
    return self.nets
  end

  # joins the network n (an entry of scan()): the radio set up anew as a router of that network (its extended PAN ID and
  # channel), then BDB network steering. True when the radio is in it, false with msg
  def joinNet(n)
    var z = self.z
    self.state = "joining"
    self.msg = nil
    app.log("info", format("joining PAN 0x%04X on channel %d (the radio's own network and settings are cleared)", n["panId"], n["channel"]))

    var mask = 1 << n["channel"]
    if !self.configure(mask, n["extPanId"]) || !self.setup(mask)
      self.state = "nonet"
      return false
    end
    # APP_CNF_BDB_START_COMMISSIONING, network steering. Z-Stack 2.7.1 (CC2652P7) did not answer it within 2 s and
    # joined all the same: a missing answer is no failure, the state change of the radio tells the outcome
    var st = z.status(z.cmd(0x2F, 0x05, bytes("02"), 2000))
    if st != nil && st != 0
      self.msg = format("the radio refused network steering (status %d)", st)
      self.state = "nonet"
      return false
    end
    if !self.waitRouter(90000)
      self.state = "nonet"
      return false
    end

    self.joined()
    return true
  end

  # leaves the network (a Leave announced by the stack itself), then the network state is cleared: true, false with msg
  def leave()
    var z = self.z
    self.state = "leaving"
    var info = z.deviceInfo()

    if info != nil
      var d = bytes()                             # ZDO_MGMT_LEAVE_REQ to itself: its address, its IEEE, no rejoin
      d.add(info["short"], 2)
      d = d + info["ieee"]
      d.add(0, 1)
      if z.status(z.cmd(0x25, 0x34, d, 2000)) == 0
        # the stack leaves and restarts the radio: Z-Stack 2.7.1 (CC2652P7) took about 12 s for it, a command sent
        # meanwhile was not answered
        var t = SLZB.millis()
        while SLZB.millis() - t < 20000
          var f = z.poll(500)
          if f != nil && f[0] == 0x41 && f[1] == 0x80 break end   # SYS_RESET_IND
        end
      end
    end

    # a router without a network (a restart after the leave may have set the radio's settings back)
    if !self.configure(cfg["channels"], nil) || !self.setup(cfg["channels"])
      self.state = self.router ? "nonet" : "coordinator"
      return false
    end
    self.nwk = nil
    self.neigh = nil
    self.children = nil
    self.state = "nonet"
    self.msg = nil
    return true
  end

  # serves the radio for ms: messages for the node, state changes. False: the radio restarted (open() again)
  def service(ms)
    var z = self.z
    var t = SLZB.millis()
    while true
      var left = ms - (SLZB.millis() - t)
      if left <= 0 return true end
      var f = z.poll(left)
      if f != nil && !self.handle(f) return false end
    end
  end

  def handle(f)
    var z = self.z

    if f[0] == 0x44 && f[1] == 0x81                           # AF_INCOMING_MSG
      var m = z.afIncoming(f[2])
      if m == nil return true end
      stats["msgs"] += 1
      stats["lastRx"] = SLZB.millis()
      if m["cluster"] == 0x0000 && m["dstEp"] == 1
        var r = basicReply(m["data"])
        if r != nil
          self.tsn = (self.tsn + 1) & 0xFF
          if z.afDataRequest(m["sender"], m["srcEp"], 1, 0x0000, self.tsn, r) == 0 stats["basic"] += 1 end
        end
      end

    elif f[0] == 0x45 && f[1] == 0xC0 && size(f[2]) >= 1      # ZDO_STATE_CHANGE_IND
      var st = f[2][0]
      if st == self.DEV_ROUTER && self.state != "joined"
        self.joined()
        app.log("info", "the radio is back in the network")
      elif st != self.DEV_ROUTER && self.state == "joined"
        app.log("info", format("radio state %d", st))
        self.checkedAt = SLZB.millis() - CHECK_MS + 5000      # asked again in 5 s
      end

    elif f[0] == 0x41 && f[1] == 0x80                         # SYS_RESET_IND
      self.msg = "the radio restarted"
      return false
    end
    return true
  end

  # a router in a network: its state, children and neighbours. False: the radio does not answer
  def check()
    var z = self.z
    self.checkedAt = SLZB.millis()
    if self.state != "joined" return true end

    var info = z.deviceInfo()
    if info == nil info = z.deviceInfo() end      # one lost answer is no reason
    if info == nil
      self.msg = "the radio does not answer"
      return false
    end
    if info["state"] != self.DEV_ROUTER
      app.log("info", format("the radio is in no network any more (state %d)", info["state"]))
      self.nwk = nil
      self.neigh = nil
      self.state = "nonet"
      return true
    end

    self.children = info["children"]
    var n = z.mgmtLqi(info["short"], 3000)
    if n != nil
      self.neigh = n
      self.neighAt = SLZB.millis()
    end
    return true
  end

  # neighbours for the page
  def neighborList()
    if self.neigh == nil return nil end
    var out = []
    for n: self.neigh
      out.push({"short": n["short"], "ieee": hexBe(n["ieee"]), "lqi": n["lqi"], "type": n["type"],
                "relation": n["relation"], "depth": n["depth"]})
    end
    return out
  end
end

# ---------------------------------------------------------------- radios of the device

# every radio: {"id", "model", "kind" ("ezsp" / "znp" / ""), "fwType", "fwRev", "clients", "usable", "note"}
def radioList()
  var out = []
  for id: 1 .. 3
    var model = nil
    try
      model = ZB.chipModel(id)
    except 'value_error'
      continue                                    # the device has no radio with this number
    end

    var zw = ZB.isZW(id)
    var kind = (ZB.isEFR(id) && !zw) ? "ezsp" : (ZB.isCC(id) ? "znp" : "")
    var fwType = ZB.getFirmwareType(id)
    var note = nil

    if kind == ""
      note = zw ? "a Z-Wave radio" : "not a Zigbee radio"
    elif fwType == ZB.FW_ROUTER
      note = "runs the Zigbee router firmware: a router without this app"
    elif fwType == ZB.FW_STANDALONE
      note = "runs the Zigbee Hub"
    elif fwType != ZB.FW_COORDINATOR && fwType != ZB.FW_UNKNOWN
      note = "its mode is not the Zigbee coordinator"
    elif kind == "ezsp" && ember == nil
      note = "the module ember is missing"
    elif kind == "znp" && znp == nil
      note = "the module znp is missing"
    end

    out.push({"id": id, "model": model, "kind": kind, "fwType": fwType, "fwRev": ZB.getFirmwareRev(id),
              "clients": ZB.getZbClients(id), "usable": note == nil, "note": note})
  end
  return out
end

def radioOf(id)
  for r: radioList()
    if r["id"] == id return r end
  end
  return nil
end

# ---------------------------------------------------------------- the app

class App
  var drv                # the router of the radio, nil while none runs
  var heldChip           # the radio taken from its socket, 0 = none
  var phase              # while no router runs: "off" | "starting" | "waiting" | "error"
  var note               # why (waiting, error)
  var failAt, retryMs    # a radio that could not start is tried again retryMs after failAt (nil: not again)
  var cancelReq          # the page asked to stop the router: a long step (a join) looks at it
  var pageOpen, cmds, logs, lastIdle, lastStatus

  def init()
    self.heldChip = 0
    self.phase = "off"
    self.failAt = 0
    self.retryMs = 0
    self.cancelReq = false
    self.pageOpen = false
    self.cmds = []
    self.logs = []
    self.lastIdle = 0
    self.lastStatus = 0
  end

  # ---- settings ----

  def cfgLoad()
    if !FS.exists(CFG_FILE) return end
    var f = FS.open(CFG_FILE, "r")
    var c = json.load(f.read())
    f.close()
    if !isinstance(c, map)
      self.log("error", "config.json is not readable: the defaults are used")
      return
    end
    if type(c.find("chip")) == "int" cfg["chip"] = c["chip"] end
    if type(c.find("enabled")) == "bool" cfg["enabled"] = c["enabled"] end
    if type(c.find("channels")) == "int" && (c["channels"] & ALL_CHANNELS) != 0 cfg["channels"] = c["channels"] & ALL_CHANNELS end
    if type(c.find("txPower")) == "int" cfg["txPower"] = c["txPower"] end
  end

  def cfgSave()
    var f = FS.open(CFG_FILE, "w")
    f.write(json.dump(cfg))
    f.close()
  end

  # ---- page ----

  def send(m)
    if self.pageOpen BEAPP.send(ch, json.dump(m)) end
  end

  def log(level, text)
    BEAPP.log((level == "error" ? "error: " : "") .. text)
    self.logs.push([SLZB.millis(), level, text])
    if size(self.logs) > LOG_MAX self.logs.pop(0) end
    self.send({"type": "log", "ago": 0, "level": level, "text": text})
  end

  # the page's events within timeout_ms: open / close at once, commands queued for the main loop
  def page(timeout_ms)
    var p = BEAPP.receive(ch, timeout_ms)
    while p != nil
      var m = json.load(p)
      if isinstance(m, map)
        var ev = m.find("event")
        if ev == "open"
          self.pageOpen = true
          var now = SLZB.millis()
          var hist = []
          for l: self.logs hist.push([now - l[0], l[1], l[2]]) end
          self.send({"type": "logs", "list": hist})
          self.sendStatus()
        elif ev == "close"
          self.pageOpen = false
        elif ev == "msg"
          var c = json.load(str(m.find("data")))
          if isinstance(c, map)
            var name = c.find("cmd")
            if name == "stop" self.cancelReq = true end
            self.cmds.push(c)
          end
        end
      end
      p = BEAPP.receive(ch, 0)
    end
  end

  # the classes call it while they wait for the radio: the page is served, its commands wait for the main loop
  def idle()
    var now = SLZB.millis()
    if now - self.lastIdle < IDLE_MS return end
    self.lastIdle = now
    self.page(0)
    if self.pageOpen && now - self.lastStatus >= STATUS_MS self.sendStatus() end
  end

  def stateName()
    var d = self.drv
    if d == nil return self.phase end
    return d.state
  end

  def sendStatus()
    self.lastStatus = SLZB.millis()
    if !self.pageOpen return end

    var now = SLZB.millis()
    var d = self.drv
    var m = {
      "type": "status", "ver": APP_VER, "state": self.stateName(), "msg": d != nil ? d.msg : self.note,
      "enabled": cfg["enabled"], "chip": cfg["chip"], "channels": cfg["channels"], "txPower": cfg["txPower"], "radios": radioList(), "modErr": modErr,
      "msgs": stats["msgs"], "basic": stats["basic"], "restarts": stats["restarts"],
      "lastRx": stats["lastRx"] != nil ? now - stats["lastRx"] : nil,
    }
    if d != nil
      m["kind"] = d.kind()
      m["fw"] = d.fw
      m["ieee"] = d.ieee
      m["nwk"] = d.nwk
      m["children"] = d.children
      m["joinedMs"] = d.state == "joined" && d.joinedAt != nil ? now - d.joinedAt : nil
      m["neighbors"] = d.neighborList()
      m["neighborsAgo"] = d.neighAt != nil ? now - d.neighAt : nil
      var nets = []
      for n: d.nets
        nets.push({"channel": n["channel"], "panId": n["panId"], "extPanId": hexBe(n["extPanId"]), "open": n["open"],
                   "profile": n["stackProfile"], "lqi": n["lqi"], "rssi": n.find("rssi")})
      end
      m["nets"] = nets
      m["netsAgo"] = d.netsAt != nil ? now - d.netsAt : nil
    end
    self.send(m)
  end

  # waits ms with the page served (no radio running)
  def pause(ms)
    var t = SLZB.millis()
    while SLZB.millis() - t < ms
      SLZB.delay(50)
      self.idle()
    end
  end

  # ---- the radio ----

  # gives the radio back to its Zigbee socket
  def release()
    if self.heldChip != 0 ZB.suspend(self.heldChip, false) end
    self.heldChip = 0
    self.drv = nil
  end

  # no router for now: phase and why, tried again after retryMs (nil: not again)
  def halt(phase, why, retryMs)
    self.release()
    self.phase = phase
    self.note = why
    self.failAt = SLZB.millis()
    self.retryMs = retryMs
  end

  def describe(d)
    if d.state == "joined" && d.nwk != nil
      var n = d.nwk
      return format("in the network: PAN 0x%04X, channel %s, address 0x%04X", n["panId"] != nil ? n["panId"] : 0,
                    n["channel"] != nil ? str(n["channel"]) : "?", n["short"] != nil ? n["short"] : 0xFFFF)
    end
    if d.state == "coordinator" return "the radio is set up as a coordinator: joining a network clears its own network" end
    return "in no network" .. (d.msg != nil ? " (" .. d.msg .. ")" : "")
  end

  # takes the radio of the settings and starts the router on it
  def startRouter()
    var chip = cfg["chip"]
    var r = radioOf(chip)
    if r == nil
      self.halt("error", format("the device has no radio %d", chip), nil)
      return
    end
    if !r["usable"]
      self.halt("error", format("radio %d (%s): %s", chip, r["model"], r["note"]), RETRY_MS)
      return
    end
    if r["clients"] > 0
      self.halt("waiting", format("Zigbee2MQTT / ZHA is connected to radio %d: disconnect it (the router needs the radio)", chip), WAIT_MS)
      return
    end
    if ZB.suspend(chip, true) == false          # nil: SLZB-OS before v3.5.0, the radio is taken
      self.halt("waiting", format("radio %d is busy (a firmware update, a radio tool or another script)", chip), WAIT_MS)
      return
    end

    self.heldChip = chip
    self.phase = "starting"
    self.note = nil
    self.sendStatus()

    var d = r["kind"] == "ezsp" ? EzspRouter(chip) : ZnpRouter(chip)
    self.pause(r["kind"] == "ezsp" ? 500 : 6000)  # the radio settles after its socket let it go
    ZB.readBytes(chip)                            # drop what came before

    if d.open()
      self.drv = d
      self.phase = nil
      self.log("info", format("router started on radio %d (%s, %s): %s", chip, r["model"], d.fw, self.describe(d)))
    else
      self.log("error", format("radio %d: %s", chip, d.msg))
      self.halt("error", d.msg, d.unsupported ? nil : RETRY_MS)
    end
  end

  # the link to the radio was lost or the radio restarted: set up again
  def reopen()
    var d = self.drv
    stats["restarts"] += 1
    self.log("info", "setting the radio up again (" .. str(d.msg) .. ")")
    if d.open()
      self.log("info", self.describe(d))
    else
      self.log("error", d.msg)
      self.halt("error", d.msg, d.unsupported ? nil : RETRY_MS)
    end
  end

  # ---- commands of the page ----

  def needState(c, states)
    var d = self.drv
    if d == nil || states.find(d.state) == nil
      self.log("error", c .. ": not possible now (" .. self.stateName() .. ")")
      return false
    end
    return true
  end

  def settings(c)
    var chip = c.find("chip", cfg["chip"])
    var channels = c.find("channels", cfg["channels"])
    var txPower = c.find("txPower", cfg["txPower"])

    if type(chip) != "int" || (chip != 0 && radioOf(chip) == nil) return self.log("error", "no such radio") end
    if type(channels) != "int" || (channels & ALL_CHANNELS) == 0 return self.log("error", "choose at least one channel") end
    if type(txPower) != "int" || txPower < -20 || txPower > 20 return self.log("error", "TX power: -20..20 dBm") end

    var newChip = chip != cfg["chip"]
    cfg["chip"] = chip
    cfg["channels"] = channels & ALL_CHANNELS
    cfg["txPower"] = txPower
    self.cfgSave()

    if newChip
      if self.heldChip != 0
        self.log("info", format("radio %d given back to its Zigbee socket", self.heldChip))
      end
      self.release()
      self.phase = cfg["enabled"] ? "starting" : "off"
      self.retryMs = 0
    end
  end

  def runCmd(c)
    var name = c.find("cmd")
    var d = self.drv

    if name == "status"
      # sent below
    elif name == "settings"
      self.settings(c)
    elif name == "start"
      if cfg["chip"] == 0
        self.log("error", "choose a radio first")
      else
        cfg["enabled"] = true
        self.cfgSave()
        if d == nil
          self.phase = "starting"
          self.note = nil
          self.retryMs = 0                        # at once
        end
      end
    elif name == "stop"
      cfg["enabled"] = false
      self.cfgSave()
      if self.heldChip != 0
        self.log("info", format("router stopped, radio %d given back to its Zigbee socket", self.heldChip))
      end
      self.release()
      self.phase = "off"
      self.note = nil
    elif name == "leave"
      if self.needState(name, ["joined"])
        self.log("info", "leaving the network")
        if d.leave()
          self.log("info", "the radio left the network")
        else
          self.log("error", "leave: " .. str(d.msg))
        end
      end
    elif name == "refresh"
      if self.needState(name, ["joined"]) && !d.check() self.reopen() end
    elif name == "scan"
      if self.needState(name, ["nonet", "coordinator"])
        var nets = d.scan(cfg["channels"])
        self.log(nets != nil ? "info" : "error", nets != nil ? format("%d network(s) heard", size(nets)) : str(d.msg))
      end
    elif name == "join"
      if self.needState(name, ["nonet", "coordinator"])
        var want = nil
        for n: d.nets
          if hexBe(n["extPanId"]) == c.find("extPan") && n["panId"] == c.find("panId") && n["channel"] == c.find("channel") want = n end
        end
        if want == nil
          self.log("error", "join: the network is not in the last scan")
        elif !want["open"]
          self.log("error", "join: the network does not let devices join now: open permit join on it and scan again")
        elif d.joinNet(want)
          self.log("info", "joined as a router, " .. self.describe(d))
        else
          self.log("error", "join: " .. str(d.msg))
          if d.state == "joining" d.state = "nonet" end
        end
      end
    else
      self.log("error", "unknown command " .. str(name))
    end
    self.sendStatus()
  end

  # ---- the main loop ----

  def step()
    self.page(0)
    while size(self.cmds) > 0
      var c = self.cmds.pop(0)
      self.runCmd(c)
    end
    self.cancelReq = false

    var now = SLZB.millis()
    if !cfg["enabled"] || cfg["chip"] == 0
      if self.drv != nil || self.heldChip != 0 self.release() end
      self.phase = "off"
      self.page(250)
    elif self.drv == nil
      if self.retryMs != nil && now - self.failAt >= self.retryMs
        self.startRouter()
      else
        self.page(250)
      end
    else
      var d = self.drv
      if !d.service(100)
        self.reopen()
      elif d.state == "joined" && now - d.checkedAt >= CHECK_MS && !d.check()
        self.reopen()
      end
    end

    if self.pageOpen && SLZB.millis() - self.lastStatus >= STATUS_MS self.sendStatus() end
  end

  def run()
    self.cfgLoad()
    if size(modErr) > 0 self.log("error", "modules missing: " .. modErr.concat(", ")) end
    BEAPP.log("Software Zigbee Router " .. APP_VER .. " started")

    while true
      try
        self.step()
      except 'resource_busy' as e, m
        # a firmware update took the radio: every call to it raises this until the radio is taken again
        self.log("info", "a firmware update took the radio: the router starts again when it is over")
        self.heldChip = 0                         # the hold is gone, nothing to give back
        self.halt("waiting", "a firmware update has the radio", WAIT_MS)
      except .. as e, m
        self.log("error", str(e) .. ": " .. str(m))
        self.halt("error", str(m), RETRY_MS)
      end
    end
  end
end

app = App()
app.run()
