#include "transport.h"
#include "keyboard.h"
#include <algorithm>
#include <iostream>
#include <stdexcept>
using namespace sanser;
using namespace sanser::desktop;
void require(bool value,const char* message) { if(!value) throw std::runtime_error(message); }
Bytes fragment(const Bytes& bytes,unsigned index) {
  const auto count=(bytes.size()+999)/1000;
  Bytes out{static_cast<uint8_t>(index>>8),static_cast<uint8_t>(index),static_cast<uint8_t>(count>>8),static_cast<uint8_t>(count)};
  for(int i=3;i>=0;--i) out.push_back(static_cast<uint8_t>(bytes.size()>>(8*i)));
  out.insert(out.end(),bytes.begin()+index*1000,bytes.begin()+std::min<std::size_t>(bytes.size(),(index+1)*1000UL)); return out;
}
int main() {
  try {
    TxScheduler scheduler;
    const auto now=Clock::now();
    {
      RoundTripProbe probe;
      const auto first=probe.sent(now),second=probe.sent(now+std::chrono::milliseconds(5));
      require(!probe.received(999,now),"unsolicited timing responses must not create measurements");
      const auto rtt=probe.received(second,now+std::chrono::milliseconds(15));
      require(rtt && *rtt==10.0,"RTT uses a single monotonic clock and matches its own probe");
      require(!probe.received(second,now+std::chrono::milliseconds(20)),"duplicate timing responses do not bias latency");
      require(!probe.received(first,now+std::chrono::seconds(4)),"stale responses are unknown rather than current latency");
      const auto previous=probe.sent(now); probe.reset(); const auto next=probe.sent(now);
      require(next>previous && !probe.received(previous,now),"generation changes discard pending timings without reusing probe IDs");
      for(unsigned i=0;i<5;++i) (void)probe.sent(now);
      require(!probe.received(next,now),"timing probes have bounded outstanding state");
    }
    require(videoSendBudget(256*1024,20000000,true)>std::chrono::milliseconds(100),"large IDR budget includes its own serialization");
    require(videoSendBudget(8*1024*1024,1000000,true)==std::chrono::milliseconds(500),"pacing cannot create a multi-second video queue");
    require(videoSendBudget(128*1024,2000000,false,true)==std::chrono::milliseconds(1500),"mobile IDR expiry must tolerate paced serialization and a loaded sender");
    require(scheduler.push(TxScheduler::Video, {Bytes(1024, 1), now, 1}), "queue video");
    require(scheduler.push(TxScheduler::Audio, {{2}, now, 0}), "queue audio separately");
    scheduler.latestInput({{3}, now, 0}); scheduler.latestInput({{4}, now, 0});
    require(scheduler.push(TxScheduler::InputLane, {{5}, now, 0}), "queue reliable input");
    require(scheduler.push(TxScheduler::Control, {{6}, now, 0}), "queue control");
    for (const auto expected : {6,5,4,2}) {
      auto next=scheduler.pop(false);
      require(next && next->bytes.front()==expected, "pacing video must not hold priority lanes");
    }
    require(!scheduler.pop(false), "video pacing remains respected");
    require(scheduler.push(TxScheduler::Repair, {{8},now,1}), "queue repair in its own lane");
    require(scheduler.pop(true)->frame==1, "video resumes after priority traffic");
    auto repair=scheduler.pop(true);
    require(repair && repair->repair && repair->bytes.front()==8,"repair follows realtime video");
    {
      TxScheduler busy;
      require(busy.push(TxScheduler::Repair,{Bytes(1200,0x11),now,1}),"queue reference repair behind busy video");
      for(unsigned i=0;i<8;++i) {
        require(busy.push(TxScheduler::Video,{Bytes(100,0x22),now,2+i}),"continuously replenish fresh video");
        require(busy.nextVideoBytes()==100,"pacer sizes the selected fresh datagram");
        auto fresh=busy.pop(true);
        require(fresh && !fresh->repair,"reserve eight fresh opportunities per pending repair");
      }
      require(busy.push(TxScheduler::Video,{Bytes(100,0x22),now,10}),"keep the fresh lane nonempty");
      require(busy.nextVideoBytes()==1200,"pacer must reserve credit for the selected larger repair");
      require(!busy.pop(false),"repair fairness cannot bypass the wire pacer");
      require(busy.push(TxScheduler::Control,{{0x33},now,0}),"control can preempt due repair");
      require(busy.push(TxScheduler::Audio,{{0x44},now,0}),"audio can preempt due repair");
      require(busy.pop(false)->bytes.front()==0x33 && busy.pop(false)->audio,"control and audio remain ahead of repair");
      auto recovered=busy.pop(true);
      require(recovered && recovered->repair,"a reference repair cannot starve behind continuous fresh video");
      require(busy.pop(true)->frame==10,"fresh video resumes immediately after one repair slot");
      require(busy.push(TxScheduler::Repair,{{0x55},now,11}),"queue independent recovery work");
      require(busy.push(TxScheduler::Video,{{0x66},now,12}),"queue disposable realtime work");
      busy.clearRealtimeVideo();
      require(busy.pop(true)->repair,"dropping an expired fresh chain must preserve already requested repairs");
    }
    require(!scheduler.push(TxScheduler::Video, {Bytes(6*1024*1024),now,2}), "video lane memory bounded");
    require(scheduler.push(TxScheduler::InputLane, {{7},now,0}), "video overflow cannot consume key-up capacity");
    const std::string token(48,'a'); PacketCodec host(token,true),client(token,false),wrong(std::string(48,'b'),false);
    snv2::Header h; h.sequence=1; h.keyId=42;
    // Control packets have no plaintext; also exercise PKCS#7 block boundaries
    // in both directions on CommonCrypto (Mac) and BCrypt (Windows).
    for (const std::size_t length : {0U, 1U, 15U, 16U, 17U, 31U, 32U, 1000U}) {
      Bytes payload(length, 0x5a);
      try {
        for (const bool fromHost : {true, false}) {
          auto wire = (fromHost ? host : client).seal(h, payload);
          auto decoded = snv2::decodePacket(wire);
          require(decoded && decoded.payload.size() == 16 + (length / 16 + 1) * 16,
                  "IV and PKCS#7 ciphertext size");
          auto result = (fromHost ? client : host).open(wire);
          require(result && result->second == payload, "AES block boundary round trip");
          ++h.sequence;
        }
      } catch (const std::exception& error) {
        throw std::runtime_error("AES payload length " + std::to_string(length) + ": " + error.what());
      }
    }
    const Bytes secret{1,2,3,4,5,6,7,8,9,10};
    auto packet=host.seal(h,secret); auto opened=client.open(packet);
    require(opened && opened->second==secret,"encrypted payload round trip");
    require(std::search(packet.begin(),packet.end(),secret.begin(),secret.end())==packet.end(),"plaintext must not appear on wire");
    require(!host.open(packet) && !wrong.open(packet),"reject reflection and wrong session");
    for(size_t i=0;i<packet.size();++i) { auto damaged=packet; damaged[i]^=1; require(!client.open(damaged),"reject tampered packet"); }
    auto truncated=packet; truncated.pop_back(); require(!client.open(truncated),"reject truncation");
    h.keyId++; require(packet!=host.seal(h,secret),"restart changes IV");
    h.sequence++; require(packet!=host.seal(h,secret),"sequence changes IV");
    require(host.open(client.seal(h,{})).has_value(),"reverse direction empty keepalive");
    // Reusing algorithm providers must never reuse mutable hash/key/IV state.
    // Exercise simultaneous sessions and key changes on the same worker thread.
    std::atomic<unsigned> cryptoFailures{0}; std::vector<std::thread> cryptoWorkers;
    const auto cryptoBegan=Clock::now();
    for(unsigned worker=0;worker<4;++worker) cryptoWorkers.emplace_back([worker,&cryptoFailures] {
      try {
        PacketCodec hosts[]{PacketCodec(std::string(48,static_cast<char>('c'+worker)),true),PacketCodec(std::string(48,static_cast<char>('k'+worker)),true)};
        PacketCodec clients[]{PacketCodec(std::string(48,static_cast<char>('c'+worker)),false),PacketCodec(std::string(48,static_cast<char>('k'+worker)),false)};
        for(unsigned i=0;i<2048;++i) {
          snv2::Header header; header.sequence=i+1; header.keyId=7;
          const unsigned session=i%2;
          Bytes plain(i%17==0 ? 0 : 1000,static_cast<std::uint8_t>(i));
          const auto wire=hosts[session].seal(header,plain);
          const auto opened=clients[session].open(wire);
          if(!opened || opened->second!=plain || clients[1-session].open(wire)) ++cryptoFailures;
        }
      } catch(...) { ++cryptoFailures; }
    });
    for(auto& thread:cryptoWorkers) thread.join();
    require(cryptoFailures==0,"cached crypto provider mixed concurrent sessions, keys or message state");
    std::cout<<"Crypto stress: 8192 authenticated media/control round trips across four threads in "
      <<std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now()-cryptoBegan).count()<<" ms\n";
    ReplayWindow replay; require(!replay.accept(0),"zero sequence"); require(replay.accept(10),"new sequence"); require(replay.accept(9),"reordering"); require(!replay.accept(9),"duplicate"); require(replay.accept(3000),"window jump"); require(!replay.accept(10),"old sequence"); require(replay.accept(2999),"within new window");
    Input key{Input::Key,0,0,4,0,true}; auto decoded=decodeInput(encodeInput(key)); require(decoded && decoded->code==4 && decoded->down,"key round trip");
    require(!decodeInput(Bytes(9)),"truncated input"); key.code=0; require(!decodeInput(encodeInput(key)),"invalid HID key"); key.kind=Input::Button; key.code=3; require(!decodeInput(encodeInput(key)),"invalid mouse button");
    Input scroll{Input::Scroll,100,200,0,-120,false}; decoded=decodeInput(encodeInput(scroll)); require(decoded && decoded->delta==-120,"signed wheel");
    scroll.code=1;decoded=decodeInput(encodeInput(scroll));require(decoded && decoded->code==1 && decoded->delta==-120,"horizontal wheel round trip");
    scroll.code=2;scroll.delta=-37;decoded=decodeInput(encodeInput(scroll));require(decoded && decoded->code==2 && decoded->delta==-37,"precise vertical scroll round trip");
    scroll.code=3;decoded=decodeInput(encodeInput(scroll));require(decoded && decoded->code==3,"precise horizontal scroll round trip");
    scroll.code=4;require(!decodeInput(encodeInput(scroll)),"unsupported scroll axis accepted");
    require(hidFromMac(macKey(4))==4 && hidFromWindows(windowsKey(4))==4,"keyboard mapping round trip");
    Bytes frame{0,0,7,128,0,0,4,56}; frame.resize(2508,77); h.frameId=1; h.flags=snv2::kFlagKeyFrame;
    Reassembler frames; require(!frames.push(h,fragment(frame,2)),"partial frame"); require(!frames.push(h,fragment(frame,0)),"out of order partial"); require(!frames.push(h,fragment(frame,0)),"duplicate fragment"); auto ready=frames.push(h,fragment(frame,1)); require(ready && ready->width==1920 && ready->height==1080 && ready->keyframe && ready->data==Bytes(2500,77),"reassembled frame");
    require(!frames.push(h,fragment(frame,0)),"completed frame cannot replay"); h.frameId=2; auto malformed=fragment(frame,0); malformed[2]=255; require(!frames.push(h,malformed),"invalid fragment count");
    {
      Reassembler receiving; TxScheduler sending;
      Bytes idr{0,0,7,128,0,0,4,56}; idr.resize(64008,0x3c);
      auto header=h; header.frameId=1; header.flags=snv2::kFlagKeyFrame;
      for(unsigned index=0;index<(idr.size()+999)/1000;++index)
        if(index!=7) require(!receiving.push(header,fragment(idr,index)),"IDR remains incomplete after one dropped datagram");
      Bytes predicted{0,0,7,128,0,0,4,56}; predicted.resize(3508,0x4d);
      for(unsigned id=2;id<=5;++id) {
        header.frameId=id; header.flags=0;
        for(unsigned index=0;index<(predicted.size()+999)/1000;++index)
          require(!receiving.push(header,fragment(predicted,index)),"dependent P-pictures wait for the damaged reference");
      }
      require(sending.push(TxScheduler::Repair,{fragment(idr,7),now,1}),"queue the missing IDR fragment for retransmission");
      bool recovered=false;
      for(unsigned i=0;i<32 && !recovered;++i) {
        require(sending.push(TxScheduler::Video,{Bytes(1000,0x5e),now,6+i}),"new video keeps the realtime lane busy during repair");
        auto outgoing=sending.pop(true);
        if(!outgoing->repair) continue;
        header.frameId=1; header.flags=snv2::kFlagKeyFrame|snv2::kFlagRetransmitted;
        const auto restored=receiving.push(header,outgoing->bytes);
        require(restored && restored->id==1 && restored->data==Bytes(64000,0x3c),"bounded repair restores the original IDR while new video is queued");
        for(unsigned id=2;id<=5;++id) {
          const auto dependent=receiving.take();
          require(dependent && dependent->id==id && !dependent->keyframe && dependent->data==Bytes(3500,0x4d),"repair immediately releases the preserved dependent P-chain");
        }
        recovered=true;
      }
      require(recovered,"continuous fresh traffic must not starve recovery and freeze a complete P-chain");
    }
    {
      Reassembler reordered; auto header=h; header.frameId=1; header.flags=snv2::kFlagKeyFrame;
      require(!reordered.push(header,fragment(frame,0)) && !reordered.push(header,fragment(frame,2)),"IDR is missing its middle fragment");
      auto later=header; later.frameId=2; later.flags=0;
      Bytes predicted{0,0,7,128,0,0,4,56}; predicted.resize(900,0x55);
      require(!reordered.push(later,fragment(predicted,0)),"a complete dependent P-picture must not erase the incomplete IDR");
      require(reordered.assemblingKeyframe(),"the pending reference keyframe survives UDP reordering");
      const auto repaired=reordered.push(header,fragment(frame,1));
      require(repaired && repaired->id==1 && repaired->keyframe && repaired->data==Bytes(2500,77),"late repair must complete the original IDR");
      require(reordered.lostFragments()==0,"late original packets and their provisional NACKs are not proof of packet loss");
      const auto dependent=reordered.take();
      require(dependent && dependent->id==2 && !dependent->keyframe && dependent->data==Bytes(892,0x55),"release the already complete P-picture immediately after its repaired reference");
      require(reordered.receivedBytes()==3408,"goodput counts unique payload bytes, excluding fragment headers");
      require(!reordered.take(),"a recovered picture must not be delivered twice");
      header.frameId=3; header.flags=0;
      require(!reordered.push(header,fragment(frame,0)),"start missing reference P-picture");
      later.frameId=4;
      require(!reordered.push(later,fragment(predicted,0)),"later P-picture waits for a known incomplete reference");
      header.frameId=5; header.flags=snv2::kFlagKeyFrame;
      const auto fresh=reordered.push(header,fragment(predicted,0));
      require(fresh && fresh->id==5 && fresh->keyframe,"a fresh complete IDR immediately bypasses the broken reference chain");
      require(!reordered.take() && !reordered.push(later,fragment(predicted,0)),"old repaired or buffered pictures cannot follow a newer IDR");
    }
    {
      Reassembler stalled; auto header=h; header.frameId=1; header.flags=snv2::kFlagKeyFrame;
      require(!stalled.push(header,fragment(frame,0)),"start an unrepairable startup IDR");
      Bytes predicted{0,0,7,128,0,0,4,56}; predicted.resize(900,0x33);
      header.frameId=2; header.flags=0;
      require(!stalled.push(header,fragment(predicted,0)),"hold the dependent picture during bounded repair");
      bool timeout=false; (void)stalled.repairs(timeout,Clock::now()+std::chrono::seconds(1));
      require(timeout,"unrepairable reference eventually expires");
      require(stalled.lostFragments()==2,"expiry counts each actually missing fragment once");
      require(!stalled.take() && stalled.awaitingReference(),"expired reference must require a fresh IDR rather than decode an invalid P-picture");
      header.frameId=3; header.flags=snv2::kFlagKeyFrame;
      const auto after=stalled.push(header,fragment(predicted,0));
      require(after && after->id==3 && !stalled.awaitingReference(),"fresh IDR resumes after reference expiry without replaying old P-pictures");
    }
    {
      Reassembler unseen; auto header=h; header.frameId=2; header.flags=0;
      Bytes predicted{0,0,7,128,0,0,4,56}; predicted.resize(900,0x66);
      require(!unseen.push(header,fragment(predicted,0)),"P-picture arriving before any IDR fragment cannot advance the replay watermark");
      header.frameId=1; header.flags=snv2::kFlagKeyFrame;
      require(!unseen.push(header,fragment(frame,0)) && !unseen.push(header,fragment(frame,2)),"late unseen IDR is still accepted after the newer P-picture");
      const auto idr=unseen.push(header,fragment(frame,1));
      const auto dependent=unseen.take();
      require(idr && idr->id==1 && dependent && dependent->id==2,"unseen late IDR restores its already buffered dependent picture");
    }
    {
      Reassembler gap; auto header=h; header.frameId=1; header.flags=snv2::kFlagKeyFrame;
      Bytes predicted{0,0,7,128,0,0,4,56}; predicted.resize(900,0x66);
      require(gap.push(header,fragment(predicted,0)).has_value(),"establish a live reference chain");
      header.frameId=3; header.flags=0;
      require(!gap.push(header,fragment(predicted,0)),"a whole missing P-picture holds its dependent picture");
      header.frameId=2;
      const auto recovered=gap.push(header,fragment(predicted,0));
      const auto dependent=gap.take();
      require(recovered && recovered->id==2 && dependent && dependent->id==3,"an unseen late P-reference recovers without waiting for another IDR");
      header.frameId=5;
      require(!gap.push(header,fragment(predicted,0)),"another missing whole picture remains bounded");
      bool expired=false; (void)gap.repairs(expired,Clock::now()+std::chrono::seconds(1));
      require(expired && gap.awaitingReference(),"an unrecovered whole-picture gap eventually requires a fresh IDR");
    }
    {
      Reassembler whole; auto header=h; header.frameId=1; header.flags=snv2::kFlagKeyFrame;
      Bytes predicted{0,0,7,128,0,0,4,56}; predicted.resize(900,0x55);
      require(whole.push(header,fragment(predicted,0)).has_value(),"establish a reference before a whole-picture loss");
      header.frameId=3; header.flags=0;
      const auto began=Clock::now();
      require(!whole.push(header,fragment(predicted,0),began),"a later picture reveals a wholly missing reference");
      bool timeout=false;
      require(whole.repairs(timeout,began).empty() && !timeout,"a wholly missing picture gets a reorder grace before repair");
      const auto request=whole.repairs(timeout,began+std::chrono::milliseconds(4));
      require(!timeout && request.size()==1 && request.front().frame==2 && request.front().missing==std::vector<std::uint16_t>{0},
        "a wholly missing picture requests its first fragment instead of waiting for expiry");
      require(whole.repairs(timeout,began+std::chrono::milliseconds(6)).empty(),"whole-picture repair respects retry spacing");
      header.frameId=2; header.flags=snv2::kFlagRetransmitted;
      const auto recovered=whole.push(header,fragment(predicted,0),began+std::chrono::milliseconds(8));
      const auto dependent=whole.take();
      require(recovered && recovered->id==2 && dependent && dependent->id==3,"a repaired whole picture releases its dependent picture without an IDR");
      require(whole.repairs(timeout,began+std::chrono::milliseconds(40)).empty() && !timeout,"no repair remains after the chain is restored");
      header.frameId=5; header.flags=0;
      require(!whole.push(header,fragment(predicted,0),began+std::chrono::milliseconds(50)),"hold behind another missing picture");
      header.frameId=6; header.flags=snv2::kFlagKeyFrame;
      require(!whole.push(header,fragment(frame,0),began+std::chrono::milliseconds(50)),"a fresh IDR starts behind the gap");
      (void)whole.repairs(timeout,began+std::chrono::milliseconds(50));
      for(const auto& repair:whole.repairs(timeout,began+std::chrono::milliseconds(60)))
        require(repair.frame==6,"an arriving IDR supersedes whole-picture repair");
    }
    {
      // 1 Mbps makes the timed tail estimate ~20 ms, so only the later picture can explain an earlier NACK.
      Reassembler tail(1000000); auto header=h; header.frameId=1; header.flags=snv2::kFlagKeyFrame;
      Bytes predicted{0,0,7,128,0,0,4,56}; predicted.resize(900,0x22);
      const auto began=Clock::now();
      require(tail.push(header,fragment(predicted,0),began).has_value(),"establish a reference before a tail loss");
      header.frameId=2; header.flags=0;
      require(!tail.push(header,fragment(frame,0),began) && !tail.push(header,fragment(frame,1),began),"a picture is missing only its tail");
      bool timeout=false;
      require(tail.repairs(timeout,began+std::chrono::milliseconds(5)).empty(),"a possibly still-paced tail is not requested early");
      header.frameId=3;
      require(!tail.push(header,fragment(predicted,0),began+std::chrono::milliseconds(5)),"a later picture arrives behind the missing tail");
      require(tail.repairs(timeout,began+std::chrono::milliseconds(6)).empty(),"a later picture still allows a reorder grace");
      const auto request=tail.repairs(timeout,began+std::chrono::milliseconds(9));
      require(!timeout && request.size()==1 && request.front().frame==2 && request.front().missing==std::vector<std::uint16_t>{2},
        "a later picture proves the earlier tail was sent and lost");
    }
    {
      Reassembler repaired; auto header=h; header.frameId=1; header.flags=snv2::kFlagKeyFrame;
      require(!repaired.push(header,fragment(frame,0)) && !repaired.push(header,fragment(frame,2)),"start a reference with one genuinely missing fragment");
      header.flags|=snv2::kFlagRetransmitted;
      require(repaired.push(header,fragment(frame,1)).has_value() && repaired.lostFragments()==1,"a unique repair counts one observed lost fragment");
      require(!repaired.push(header,fragment(frame,1)) && repaired.lostFragments()==1,"duplicate repair cannot inflate loss feedback");
      require(repaired.receivedBytes()==2508,"duplicate repair cannot inflate delivered goodput");
    }
    require(!frames.push(h,fragment(frame,0)) && !frames.push(h,fragment(frame,2)),"missing fragment remains incomplete");
    bool expired=false;
    const auto requests=frames.repairs(expired,Clock::now()+std::chrono::milliseconds(4));
    require(!expired && requests.size()==1 && requests.front().frame==2 && requests.front().missing==std::vector<std::uint16_t>{1},"NACK names only the missing fragment");
    require(frames.push(h,fragment(frame,1)).has_value(),"repaired fragment completes the existing assembly");
    {
      Bytes large{0,0,7,128,0,0,4,56}; large.resize(256*1024,0x44);
      Reassembler paced(20000000,true); h.frameId=3;
      require(!paced.push(h,fragment(large,0)),"large IDR starts incomplete");
      const auto began=Clock::now();
      require(paced.repairs(expired,began+std::chrono::milliseconds(35)).empty() && !expired,"do not NACK the tail still being paced by the sender");
      require(!paced.push(h,fragment(large,2)),"interior gap before later fragment");
      const auto gap=paced.repairs(expired,began+std::chrono::milliseconds(36));
      require(gap.size()==1 && gap.front().missing==std::vector<std::uint16_t>{1},"repair only the actual interior loss, not the unsent tail");
      require(paced.repairs(expired,began+std::chrono::milliseconds(70),std::chrono::milliseconds(120)).empty(),"do not spend WAN repair retries before the previous NACK can return");
      (void)paced.repairs(expired,began+std::chrono::milliseconds(220));
      require(!expired,"a normal WAN repair RTT must not expire the entire keyframe");
      (void)paced.repairs(expired,began+std::chrono::seconds(1));
      require(expired,"unrepairable pictures retain a bounded deadline");
    }
    {
      Bytes pacedFrame{0,0,7,128,0,0,4,56};pacedFrame.resize(128*1024,0x44);
      Reassembler receiving(2000000,false,true);auto header=h;header.frameId=1;header.flags=snv2::kFlagKeyFrame;
      require(!receiving.push(header,fragment(pacedFrame,0)),"start paced repair-progress regression");
      const auto began=Clock::now();bool deadline=false;
      // The sender is briefly stalled. Three bounded requests can name tail
      // fragments that it has not attempted yet and therefore cannot repair.
      for(unsigned attempt=0;attempt<3;++attempt) {
        const auto early=receiving.repairs(deadline,began+std::chrono::milliseconds(500+20*attempt),std::chrono::milliseconds(20));
        require(!deadline && !early.empty(),"repair-progress fixture must consume the no-progress retries");
      }
      require(!receiving.push(header,fragment(pacedFrame,0)),"duplicate original must stay incomplete");
      require(receiving.repairs(deadline,began+std::chrono::milliseconds(580),std::chrono::milliseconds(20)).empty(),"duplicate fragments must not renew an exhausted no-progress repair budget");
      const auto count=(pacedFrame.size()+999)/1000;
      for(std::size_t index=1;index+1<count;++index)
        require(!receiving.push(header,fragment(pacedFrame,static_cast<std::uint16_t>(index))),"tail must remain genuinely missing");
      const auto actual=receiving.repairs(deadline,began+std::chrono::milliseconds(600),std::chrono::milliseconds(20));
      require(!deadline && actual.size()==1 && actual[0].missing==std::vector<std::uint16_t>{static_cast<std::uint16_t>(count-1)},"fresh fragment progress must renew repair for the genuinely lost tail");
      header.flags|=snv2::kFlagRetransmitted;
      require(receiving.push(header,fragment(pacedFrame,static_cast<std::uint16_t>(count-1))).has_value(),"renewed tail repair must complete the existing IDR without a reset");
    }
    {
      // A sender/receiver scheduling pause shifts the paced tail's arrival.
      // Fresh consecutive progress must not NACK a whole still-paced suffix.
      Reassembler receiving(2000000,false,true);auto header=h;header.frameId=1;header.flags=snv2::kFlagKeyFrame;
      Bytes picture{0,0,7,128,0,0,4,56};picture.resize(128*1024,0x65);
      const auto began=Clock::now();
      for(unsigned index=0;index<64;++index)
        require(!receiving.push(header,fragment(picture,index),began+std::chrono::milliseconds(index*3)),"paced test picture unexpectedly complete");
      // Resume after the original whole-frame serialization estimate passed.
      require(!receiving.push(header,fragment(picture,64),began+std::chrono::milliseconds(650)),"resumed paced picture unexpectedly complete");
      bool expired=false;
      require(receiving.repairs(expired,began+std::chrono::milliseconds(655),std::chrono::milliseconds(20)).empty() && !expired,"resumed pacing must not repair the unsent suffix using an obsolete start timestamp");
      // Repeated copies cannot postpone a genuine tail loss indefinitely.
      require(!receiving.push(header,fragment(picture,64),began+std::chrono::milliseconds(950)),"duplicate completed the paced picture");
      require(!receiving.repairs(expired,began+std::chrono::milliseconds(960),std::chrono::milliseconds(20)).empty() && !expired,"duplicates postponed real tail repair");
    }
    {
      Bytes pacedFrame{0,0,7,128,0,0,4,56};pacedFrame.resize(128*1024,0x44);
      Reassembler receiving(1000000,false,true);auto header=h;header.frameId=1;header.flags=snv2::kFlagKeyFrame;
      require(!receiving.push(header,fragment(pacedFrame,0)),"start slow paced IDR");
      const auto began=Clock::now();bool deadline=false;
      require(receiving.repairs(deadline,began+std::chrono::milliseconds(500),std::chrono::milliseconds(20)).empty() && !deadline,"tail repair must use actual serialization, not the capped 500ms expiry budget");
      (void)receiving.repairs(deadline,began+std::chrono::seconds(2));
      require(deadline && receiving.awaitingReference(),"renewed repair must preserve the hard incomplete-frame deadline");
    }
    std::cout<<"Transport: encryption, tamper, replay, input and reassembly passed\n";
    return 0;
  } catch(const std::exception& error) { std::cerr<<error.what()<<'\n'; return 1; }
}
