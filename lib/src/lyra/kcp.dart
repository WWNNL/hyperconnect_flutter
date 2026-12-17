import 'dart:typed_data';

const int kcpCmdPush = 81;
const int kcpCmdAck = 82;
const int kcpCmdWask = 83;
const int kcpCmdWins = 84;

const int _askSend = 1;
const int _askTell = 2;

class _Segment {
  int conv = 0;
  int cmd = 0;
  int frg = 0;
  int wnd = 0;
  int ts = 0;
  int sn = 0;
  int una = 0;
  Uint8List data = Uint8List(0);
  int resendts = 0;
  int rto = 0;
  int fastack = 0;
  int xmit = 0;
}

int _min(int a, int b) => a < b ? a : b;
int _max(int a, int b) => a > b ? a : b;

class Kcp {
  int conv;
  final void Function(Uint8List) output;

  int mtu = 1400;
  int mss = 1376;
  int state = 0;
  int sndUna = 0;
  int sndNxt = 0;
  int rcvNxt = 0;
  int ssthresh = 2;
  int rxRttval = 0;
  int rxSrtt = 0;
  int rxRto = 200;
  int rxMinrto = 100;
  int sndWnd = 32;
  int rcvWnd = 128;
  int rmtWnd = 128;
  int cwnd = 0;
  int probe = 0;
  int current = 0;
  int interval = 100;
  int tsFlush = 100;
  bool updated = false;
  int tsProbe = 0;
  int probeWait = 0;
  int deadLink = 20;
  int incr = 0;
  int nodelay = 0;
  int fastresend = 0;
  int fastlimit = 5;
  int nocwnd = 0;
  bool stream = false;

  final List<_Segment> _sndQueue = [];
  final List<_Segment> _sndBuf = [];
  final List<_Segment> _rcvQueue = [];
  final List<_Segment> _rcvBuf = [];
  final List<({int sn, int ts})> _acklist = [];

  Kcp(this.conv, this.output);

  void setNodelay(bool nodelayFlag, int resend, int nc, bool noCwnd) {
    nodelay = nodelayFlag ? 1 : 0;
    if (nodelay == 1) {
      interval = 20;
      rxMinrto = 30;
    } else {
      interval = 100;
      rxMinrto = 100;
    }
    fastresend = resend;
    nocwnd = noCwnd ? 1 : 0;
  }

  void setWndSize(int sndWnd, int rcvWnd) {
    if (sndWnd > 0) this.sndWnd = sndWnd;
    if (rcvWnd > 0) this.rcvWnd = rcvWnd;
  }

  void setMtu(int mtu) {
    if (mtu < 50) return;
    this.mtu = mtu;
    mss = mtu - 24;
  }

  int get waitSnd => _sndBuf.length + _sndQueue.length;

  int _wndUnused() {
    if (_rcvQueue.length < rcvWnd) return rcvWnd - _rcvQueue.length;
    return 0;
  }

  void _updateAck(int rtt) {
    if (rxSrtt == 0) {
      rxSrtt = rtt;
      rxRttval = rtt >> 1;
      rxRto = rtt + rxMinrto;
      if (rxRto < rxMinrto) rxRto = rxMinrto;
    } else {
      final delta = rtt > rxSrtt ? rtt - rxSrtt : rxSrtt - rtt;
      rxRttval = (3 * rxRttval + delta) >> 2;
      rxSrtt = (7 * rxSrtt + rtt) >> 3;
      if (rxSrtt < 1) rxSrtt = 1;
      final rto = rxSrtt + _max(interval, rxRttval << 2);
      rxRto = rto.clamp(rxMinrto, 60000);
    }
  }

  void _shrinkBuf() {
    sndUna = _sndBuf.isEmpty ? sndNxt : _sndBuf.first.sn;
  }

  void _parseUna(int una) {
    while (_sndBuf.isNotEmpty && una - _sndBuf.first.sn > 0) {
      _sndBuf.removeAt(0);
    }
  }

  void _parseAck(int sn) {
    if (sn - sndUna < 0) return;
    if (sn - sndNxt >= 0) return;
    for (var i = 0; i < _sndBuf.length; i++) {
      final seg = _sndBuf[i];
      if (seg.sn == sn) {
        final rtt = current - seg.ts;
        if (rtt >= 0) _updateAck(rtt);
        _sndBuf.removeAt(i);
        break;
      }
    }
  }

  void _ackPush(int sn, int ts) {
    _acklist.add((sn: sn, ts: ts));
  }

  void _moveRcvBufToRcvQueue() {
    while (_rcvBuf.isNotEmpty &&
        _rcvBuf.first.sn == rcvNxt &&
        _rcvQueue.length < rcvWnd) {
      _rcvQueue.add(_rcvBuf.removeAt(0));
      rcvNxt++;
    }
  }

  void _parseData(_Segment newSeg) {
    final sn = newSeg.sn;
    if (sn - (rcvNxt + rcvWnd) >= 0) return;
    var repeat = false;
    var insertAt = _rcvBuf.length;
    for (var i = _rcvBuf.length - 1; i >= 0; i--) {
      final seg = _rcvBuf[i];
      if (seg.sn == sn) {
        repeat = true;
        break;
      }
      if (sn - seg.sn < 0)
        insertAt = i;
      else
        break;
    }
    if (!repeat) {
      _rcvBuf.insert(insertAt, newSeg);
    }
    _moveRcvBufToRcvQueue();
  }

  void _encodeAndSend(_Segment seg) {
    final out = Uint8List(24 + seg.data.length);
    final bd = ByteData.sublistView(out);
    bd.setUint32(0, seg.conv, Endian.little);
    out[4] = seg.cmd;
    out[5] = seg.frg;
    bd.setUint16(6, seg.wnd, Endian.little);
    bd.setUint32(8, seg.ts, Endian.little);
    bd.setUint32(12, seg.sn, Endian.little);
    bd.setUint32(16, seg.una, Endian.little);
    bd.setUint32(20, seg.data.length, Endian.little);
    out.setAll(24, seg.data);
    output(out);
  }

  void _flush() {
    if (!updated) return;
    final currentNow = current;
    // Move queued messages into the send buffer within the window.
    var window = _min(sndWnd, rmtWnd);
    if (nocwnd == 0) window = _min(cwnd, window);
    while (sndNxt - (sndUna + window) < 0 && _sndQueue.isNotEmpty) {
      final seg = _sndQueue.removeAt(0);
      seg.conv = conv;
      seg.cmd = kcpCmdPush;
      seg.wnd = _wndUnused();
      seg.ts = 0;
      seg.una = rcvNxt;
      seg.sn = sndNxt++;
      _sndBuf.add(seg);
    }
    // Flush pending ACKs.
    for (final ack in _acklist) {
      final seg = _Segment()
        ..conv = conv
        ..cmd = kcpCmdAck
        ..frg = 0
        ..wnd = _wndUnused()
        ..ts = ack.ts
        ..sn = ack.sn
        ..una = rcvNxt;
      _encodeAndSend(seg);
    }
    _acklist.clear();

    if (probe & _askSend != 0) {
      final seg = _Segment()
        ..conv = conv
        ..cmd = kcpCmdWask
        ..wnd = _wndUnused()
        ..una = rcvNxt;
      _encodeAndSend(seg);
    }
    if (probe & _askTell != 0) {
      final seg = _Segment()
        ..conv = conv
        ..cmd = kcpCmdWins
        ..wnd = _wndUnused()
        ..una = rcvNxt;
      _encodeAndSend(seg);
    }
    probe = 0;

    final resent = fastresend > 0 ? fastresend : 0x7fffffff;
    var change = 0;
    var lost = false;
    for (final seg in List<_Segment>.of(_sndBuf)) {
      var needsend = false;
      if (seg.xmit == 0) {
        seg.xmit++;
        seg.rto = rxRto;
        seg.resendts = currentNow + seg.rto;
        seg.fastack = 0;
        needsend = true;
      } else if (currentNow - seg.resendts >= 0) {
        seg.xmit++;
        seg.rto = _min(seg.rto * 2, 60000);
        seg.resendts = currentNow + seg.rto;
        seg.fastack = 0;
        lost = true;
        needsend = true;
      } else if (seg.fastack >= resent && seg.xmit <= fastlimit) {
        seg.xmit++;
        seg.fastack = 0;
        seg.resendts = currentNow + seg.rto;
        change++;
        needsend = true;
      }
      if (needsend) {
        seg.ts = currentNow;
        seg.wnd = _wndUnused();
        seg.una = rcvNxt;
        seg.cmd = kcpCmdPush;
        _encodeAndSend(seg);
        if (seg.xmit >= deadLink) state = -1;
      }
    }
    if (change > 0 || lost) {
      final flight = sndNxt - sndUna;
      if (lost) {
        ssthresh = _max(flight ~/ 2, 2);
        cwnd = ssthresh;
        incr = 0;
      } else if (nocwnd == 0) {
        if (cwnd < ssthresh) {
          cwnd += 1;
          incr += mss;
        } else {
          if (incr < mss) incr = mss;
          incr += (mss * mss) ~/ incr + (mss ~/ 16);
          if ((cwnd + 1) * mss <= incr) cwnd += 1;
        }
        if (cwnd > rmtWnd) {
          cwnd = rmtWnd;
          incr = cwnd * mss;
        }
      }
    }
  }

  void update(int ms) {
    current = ms;
    if (!updated) {
      updated = true;
      tsFlush = current;
    }
    var slap = current - tsFlush;
    if (slap >= 10000 || slap < -10000) {
      tsFlush = current;
      slap = 0;
    }
    if (slap >= 0) {
      tsFlush += interval;
      if (current - tsFlush >= 0) tsFlush = current + interval;
      _flush();
    }
  }

  void flush() => _flush();

  void flushAck() {
    // Flush pending ACKs (and any queued output) immediately.
    _flush();
  }

  void send(List<int> data, {int offset = 0, int? length}) {
    final len = length ?? (data.length - offset);
    if (len < 0) throw const FormatException('invalid KCP send length');
    final count = len == 0 ? 1 : (len + mss - 1) ~/ mss;
    if (count > 255) throw const FormatException('KCP message too large');
    for (var i = 0; i < count; i++) {
      final segLen = len == 0 ? 0 : _min(len - i * mss, mss);
      final start = offset + i * mss;
      final seg = _Segment()
        ..frg = count - i - 1
        ..data = segLen == 0
            ? Uint8List(0)
            : Uint8List.fromList(data.sublist(start, start + segLen));
      _sndQueue.add(seg);
    }
  }

  int? peekSize() {
    if (_rcvQueue.isEmpty) return null;
    final required = _rcvQueue.first.frg + 1;
    if (_rcvQueue.length < required) return null;
    var length = 0;
    for (var i = 0; i < required; i++) {
      length += _rcvQueue[i].data.length;
    }
    return length;
  }

  Uint8List? recv() {
    final size = peekSize();
    if (size == null) return null;
    final required = _rcvQueue.first.frg + 1;
    final out = Uint8List(size);
    var offset = 0;
    for (var i = 0; i < required; i++) {
      final seg = _rcvQueue.removeAt(0);
      out.setAll(offset, seg.data);
      offset += seg.data.length;
    }
    _moveRcvBufToRcvQueue();
    return out;
  }

  /// Feeds one UDP datagram containing one or more KCP segments.
  void input(List<int> raw) {
    final data = raw is Uint8List ? raw : Uint8List.fromList(raw);
    var offset = 0;
    final prevUna = sndUna;
    var maxack = 0;
    var latestTs = 0;
    var flag = false;
    while (offset + 24 <= data.length) {
      final bd = ByteData.sublistView(data);
      final conv = bd.getUint32(offset, Endian.little);
      if (conv != this.conv) {
        throw const FormatException('unknown KCP conversation');
      }
      final cmd = data[offset + 4];
      final frg = data[offset + 5];
      final wnd = bd.getUint16(offset + 6, Endian.little);
      final ts = bd.getUint32(offset + 8, Endian.little);
      final sn = bd.getUint32(offset + 12, Endian.little);
      final una = bd.getUint32(offset + 16, Endian.little);
      final len = bd.getUint32(offset + 20, Endian.little);
      final total = 24 + len;
      if (offset + total > data.length) {
        throw const FormatException('truncated KCP segment');
      }
      final body = Uint8List.sublistView(data, offset + 24, offset + total);
      offset += total;

      rmtWnd = wnd;
      _parseUna(una);
      _shrinkBuf();

      switch (cmd) {
        case kcpCmdAck:
          if (current - ts >= 0) _updateAck(current - ts);
          _parseAck(sn);
          _shrinkBuf();
          if (!flag) {
            flag = true;
            maxack = sn;
            latestTs = ts;
          } else if (sn - maxack > 0) {
            maxack = sn;
            latestTs = ts;
          }
        case kcpCmdPush:
          if (sn - (rcvNxt + rcvWnd) < 0) {
            _ackPush(sn, ts);
            if (sn - rcvNxt >= 0) {
              final seg = _Segment()
                ..conv = conv
                ..cmd = cmd
                ..frg = frg
                ..wnd = wnd
                ..ts = ts
                ..sn = sn
                ..una = una
                ..data = Uint8List.fromList(body);
              _parseData(seg);
            }
          }
        case kcpCmdWask:
          probe |= _askTell;
        case kcpCmdWins:
          break;
        default:
          throw const FormatException('unknown KCP command');
      }
    }
    if (flag) {
      if (current - latestTs >= 0) {
        _updateAck(current - latestTs);
      }
      _parseAck(maxack);
      _shrinkBuf();
      if (sndUna - prevUna > 0 && cwnd < rmtWnd && nocwnd == 0) {
        if (cwnd < ssthresh) {
          cwnd += 1;
          incr += mss;
        } else {
          if (incr < mss) incr = mss;
          incr += (mss * mss) ~/ incr + (mss ~/ 16);
          if ((cwnd + 1) * mss <= incr) cwnd += 1;
        }
        if (cwnd > rmtWnd) {
          cwnd = rmtWnd;
          incr = cwnd * mss;
        }
      }
    }
    // Window probe when the peer advertised a zero window.
    if (rmtWnd == 0) {
      if (tsProbe == 0) {
        probeWait = 7000;
        tsProbe = current + probeWait;
      } else if (current - tsProbe >= 0) {
        probeWait = _min(probeWait * 2, 120000);
        tsProbe = current + probeWait;
        probe |= _askSend;
      }
    } else {
      tsProbe = 0;
      probeWait = 0;
    }
  }
}
