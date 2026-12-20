import test from 'node:test';
import assert from 'node:assert/strict';
import {EncoderPlan,encoderLoad,captureSize,encoderPressure,plans} from '../src/core/quality';

test('the first display size hint fits physical pixels and keeps the selected screen orientation',()=>{
    assert.deepEqual(captureSize(1920,1080,1),{width:1920,height:1080});
    assert.deepEqual(captureSize(1280,720,1.5),{width:1920,height:1080});
    assert.deepEqual(captureSize(1080,1920,1),{width:1080,height:1920});
    assert.deepEqual(captureSize(1920,1080,2),{width:2560,height:1440});
    assert.deepEqual(captureSize(2560,1600,1),{width:2304,height:1440});
    assert.deepEqual(captureSize(1080,1920,2),{width:1440,height:2560});
    for(const unknown of [undefined,0,-1,Infinity,NaN])
        assert.deepEqual(captureSize(1280,720,unknown),{width:2560,height:1440});
});

test('an AV1 preview starts small and can leave on the first healthy video estimate',()=>{
    const plan=new EncoderPlan();
    const sample={codec:'AV1',latency:60,fps:29,available:1_910_000};
    plan.start(true,true);
    assert.deepEqual(plan.target,{width:768,height:432,rate:30,bitrate:950_000});
    assert.equal(plan.observe(sample),true);
    assert.equal(plan.target.width,1280);
    assert.equal(plan.target.bitrate,360_000);
    plan.observe(sample);
    assert.equal(plan.target.bitrate,1_400_000);
    for(const pressure of [{loss:.03},{latency:170},{encodeLoad:.4},{cpuLimited:true},{fps:0},{fps:undefined}]) {
        plan.start(true,true);
        plan.observe({...sample,...pressure});
        assert.equal(plan.target.width,768);
    }
});

test('only the first interval of a compact AV1 upshift has a smaller keyframe budget',()=>{
    const plan=new EncoderPlan();
    const active={codec:'AV1',latency:67,fps:28,available:1_720_000,bitrate:895_000};
    plan.start(true,true);
    for(let i=0;i<5;i++) plan.observe({...active,available:1_540_000});
    assert.equal(plan.target.width,768);
    assert.ok(plan.observe(active));
    assert.equal(plan.target.width,1280);
    assert.equal(plan.target.bitrate,360_000);
    assert.equal(plan.wakeBitrate,360_000);
    assert.ok(plan.observe(active));
    assert.equal(plan.target.bitrate,1_400_000);
    assert.equal(plan.wakeBitrate,1_000_000);
    for(let i=0;i<3;i++) plan.observe({...active,fps:12,available:720_000});
    assert.equal(plan.target.width,768);
    for(let i=0;i<5;i++) plan.observe(active);
    assert.equal(plan.target.width,768);
});

test('a nearby route, a fallback codec and a manual selection retain the normal size',()=>{
    const plan=new EncoderPlan();
    plan.start(false,true);
    assert.deepEqual(plan.target,plans.balanced);
    plan.start(true,false);
    assert.equal(plan.target.width,1280);
    plan.start(true,true);
    plan.observe({codec:'H264',latency:60,available:1_965_000});
    assert.equal(plan.target.width,1280);
    plan.select('sharp');
    plan.start(true,true);
    assert.deepEqual(plan.target,plans.sharp);
});

test('a stable distant AV1 route can recover 720p without trusting a single reading',()=>{
    for(const [available,latency,loss,expected] of [
        [2_650_000,195,0,1280],[2_650_000,280,0,768],[1_300_000,195,0,768],[2_650_000,195,.04,768]
    ]) {
        const plan=new EncoderPlan();
        plan.start(true,true);
        const report={available,latency,loss,codec:'AV1',fps:29,bitrate:890_000};
        plan.observe(report);
        assert.equal(plan.target.width,768);
        plan.observe(report);
        assert.equal(plan.target.width,expected);
    }
});

const link={latency:8,available:10_000_000,loss:0};
const clear={...link,encodeLoad:.15};
const busy={...link,encodeLoad:.87};

test('a fast link must not raise quality while the local encoder is saturated',()=>{
    const plan=new EncoderPlan();
    assert.equal(plan.observe(busy),false);
    assert.equal(plan.observe(clear),false);
    assert.equal(plan.observe(busy),false);
    assert.equal(plan.observe(busy),true);
    assert.equal(plan.current,'smooth');
    for(let i=0;i<10;i++) plan.observe(busy);
    assert.equal(plan.current,'smooth');
    // Avoid an immediate upgrade into the same CPU bottleneck.
    for(let i=0;i<5;i++) plan.observe({...link,encodeLoad:.43});
    assert.equal(plan.current,'smooth');
    for(let i=0;i<5;i++) plan.observe(clear);
    assert.equal(plan.current,'balanced');
    plan.select('sharp');
    for(let i=0;i<10;i++) plan.observe(busy);
    assert.equal(plan.current,'sharp');
});

test('use differences from one continuous RTP stream and reject missing or reset counters',()=>{
    const a={id:'video',timestamp:2000,framesEncoded:101,totalEncodeTime:2};
    const b={...a,timestamp:5000,framesEncoded:133,totalEncodeTime:4.25};
    assert.equal(encoderLoad(undefined,b),undefined);
    assert.equal(encoderLoad(a,b),.75);
    assert.equal(encoderLoad(a,{...b,totalEncodeTime:2.12,framesEncoded:116})!.toFixed(2),'0.04');
    for(const invalid of [
        {id:'other'}, {timestamp:a.timestamp}, {timestamp:12000}, {timestamp:1900},
        {framesEncoded:10}, {framesEncoded:101}, {framesEncoded:undefined},
        {totalEncodeTime:undefined}, {totalEncodeTime:0}, {totalEncodeTime:NaN}
    ]) assert.equal(encoderLoad(a,{...b,...invalid}),undefined);
});

test('CPU limitation reports work without timers and are cleared by a manual choice',()=>{
    const plan=new EncoderPlan();
    const limited={...link,cpuLimited:true};
    plan.observe(limited);
    plan.select('balanced');
    for(let i=0;i<3;i++) plan.observe(limited);
    plan.select('auto');
    assert.equal(plan.observe(limited),false);
    assert.equal(plan.observe(limited),true);
    assert.equal(plan.current,'smooth');
    for(let i=0;i<5;i++) plan.observe(link);
    assert.equal(plan.current,'balanced');
});

test('replay a loaded X11 sender without oscillating on single slow intervals',()=>{
    const plan=new EncoderPlan();
    const changes:number[]=[];
    const samples=[.130,.158,.143,.495,.596,.118,.522,.905,.992,.814,.12,.12,.12,.12,.12];
    samples.forEach((encodeLoad,i)=>{
        if(plan.observe({...link,available:6_000_000,encodeLoad})) changes.push(i);
    });
    assert.deepEqual(changes,[8,14]);
    assert.equal(plan.current,'balanced');
});

test('compare captured and encoded rates only across continuous, active intervals',()=>{
    const a={id:'rtp',mediaSourceId:'display',timestamp:1000,sourceFrames:200,framesEncoded:150};
    const b={...a,timestamp:4000,sourceFrames:285,framesEncoded:170};
    assert.equal(encoderPressure(a,b)?.missingFrames,true);
    assert.equal(encoderPressure(undefined,b),undefined);
    for(const changes of [
        {id:'other'}, {mediaSourceId:'other'}, {mediaSourceId:undefined}, {sourceFrames:undefined},
        {sourceFrames:210}, {sourceFrames:20}, {framesEncoded:1}, {framesEncoded:150}, {framesEncoded:undefined},
        {framesEncoded:220}, {timestamp:1500}, {timestamp:8000}
    ]) assert.ok(!encoderPressure(a,{...b,...changes})?.missingFrames);
});

test('only compare quantizers on a continuous stream at a settled resolution',()=>{
    const a={id:'s',mediaSourceId:'display',timestamp:0,sourceFrames:1,framesEncoded:1,
        frameWidth:1920,frameHeight:1080,qpSum:15};
    const b={...a,timestamp:3000,sourceFrames:88,framesEncoded:86,qpSum:15+85*100};
    assert.equal(encoderPressure(a,b)?.highQuantization,true);
    for(const change of [
        {frameWidth:1280},{frameHeight:800},{frameWidth:undefined},{qpSum:0},{qpSum:undefined},
        {qpSum:15+85*89},{qpSum:15+85*128},{sourceFrames:12},{mediaSourceId:'new'}
    ]) assert.ok(!encoderPressure(a,{...b,...change})?.highQuantization);
});

const scrolling={latency:8,available:8_000_000,codec:'VP8',width:1920,height:1080,
    bitrate:1_800_000,missingFrames:true};
test('sustained VP8 frame loss on a busy source scales automatic video and restores it after quiet intervals',()=>{
    const plan=new EncoderPlan();
    for(const harmless of [{missingFrames:false},{bitrate:100_000},{width:1280,height:720},{codec:'H264'}]){
        assert.equal(plan.observe(scrolling),false);
        assert.equal(plan.observe({...scrolling,...harmless}),false);
    }
    assert.deepEqual(plan.target,plans.balanced);
    assert.equal(plan.observe(scrolling),false);
    assert.equal(plan.observe(scrolling),true);
    assert.deepEqual(plan.target,{...plans.balanced,width:1280,height:720});
    const active={...scrolling,width:1280,height:720,missingFrames:false};
    for(let i=0;i<6;i++) assert.equal(plan.observe({...active,...link}),false);
    const quiet={...active,bitrate:300_000};
    assert.equal(plan.observe(quiet),false);
    assert.equal(plan.observe({...quiet,bitrate:undefined}),false);
    assert.equal(plan.observe(quiet),false);
    assert.equal(plan.observe(quiet),true);
    assert.deepEqual(plan.target,plans.balanced);
});

test('VP8 reserves headroom on a constrained route without permanently reducing text resolution',()=>{
    const plan=new EncoderPlan();
    const normal={...scrolling,latency:65,available:3_200_000,missingFrames:false};
    const limited={...plans.balanced,bitrate:2_100_000};
    assert.equal(plan.observe(normal),true);
    assert.deepEqual(plan.target,limited);
    assert.equal(plan.observe({...normal,available:3_900_000}),false);
    assert.equal(plan.observe({...normal,highQuantization:true}),true);
    assert.deepEqual(plan.target,{...limited,width:1280,height:720});
    for(let i=0;i<2;i++) plan.observe({...normal,width:1280,height:720,bitrate:700_000});
    assert.deepEqual(plan.target,limited);
    assert.equal(plan.observe({...normal,available:5_700_000}),true);
    assert.deepEqual(plan.target,plans.balanced);
    for(const clear of [{latency:7},{codec:'H264'},{available:undefined}]){
        plan.observe({...normal,...clear,highQuantization:true});
        assert.deepEqual(plan.target,plans.balanced);
    }
    plan.observe({...normal,missingFrames:true});
    assert.equal(plan.target.width,1280);
    plan.select('sharp');
    plan.observe(normal);
    assert.deepEqual(plan.target,plans.sharp);
});

test('network pressure, a new source or a fixed selection supersedes VP8 motion adaptation',()=>{
    const plan=new EncoderPlan();
    const reduce=()=>{
        plan.select('auto');
        plan.observe(scrolling);
        plan.observe(scrolling);
        assert.equal(plan.target.width,1280);
    };
    reduce();
    plan.resetMotion();
    assert.deepEqual(plan.target,plans.balanced);
    reduce();
    for(let i=0;i<2;i++) plan.observe({...scrolling,loss:.1});
    assert.deepEqual(plan.target,plans.smooth);
    reduce();
    plan.select('balanced');
    for(let i=0;i<5;i++) assert.equal(plan.observe(scrolling),false);
    assert.deepEqual(plan.target,plans.balanced);
    reduce();
    assert.equal(plan.observe({...scrolling,codec:'H264'}),true);
    assert.deepEqual(plan.target,plans.balanced);
});

test('a bandwidth-limited VP8 sender can recover from smooth using measured headroom',()=>{
    const plan=new EncoderPlan();
    const narrow={latency:65,available:2_400_000,codec:'VP8',encodeLoad:.08,loss:0};
    for(let i=0;i<8;i++) plan.observe(narrow);
    assert.deepEqual(plan.target,plans.smooth);
    const improving={...narrow,available:3_100_000};
    for(let i=0;i<4;i++) plan.observe(improving);
    assert.deepEqual(plan.target,plans.smooth);
    plan.observe({...improving,loss:.05});
    for(let i=0;i<4;i++) plan.observe(improving);
    assert.deepEqual(plan.target,plans.smooth);
    plan.observe(improving);
    assert.deepEqual(plan.target,{...plans.balanced,bitrate:2_100_000});
    for(let i=0;i<6;i++) {
        plan.observe(narrow);
        plan.observe(improving);
    }
    assert.equal(plan.current,'balanced');
});

test('automatic VP8 budgets recover in steps and tolerate small estimate changes',()=>{
    const plan=new EncoderPlan();
    const sample={latency:65,codec:'VP8',width:1920,height:1080,bitrate:1_800_000};
    const rates=[3.3,3.9,4.2,3.7,5.1,5.8,5.1,4.3,3.3].map(mbps=>{
        plan.observe({...sample,available:mbps*1e6});
        return plan.target.bitrate/1e6;
    });
    assert.deepEqual(rates,[2.1,2.1,3,3,3,4,4,3,2.1]);
    plan.observe({...sample,available:4_100_000,highQuantization:true});
    assert.deepEqual(plan.target,{width:1280,height:720,rate:30,bitrate:3_000_000});
    plan.select('balanced');
    assert.deepEqual(plan.target,plans.balanced);
});

test('remote warmup promptly follows the measured route and keeps manual profiles intact',()=>{
    const plan=new EncoderPlan();
    const low={...plans.smooth,rate:30,bitrate:1_400_000};
    plan.start(true);
    assert.deepEqual(plan.target,low);
    const narrow={available:2_400_000,latency:60,codec:'H264',loss:0};
    for(let i=0;i<6;i++) plan.observe(narrow);
    assert.deepEqual(plan.target,low);
    plan.observe({...narrow,available:2_950_000});
    assert.deepEqual(plan.target,low);
    for(let i=0;i<2;i++) plan.observe({...narrow,available:4_600_000});
    assert.equal(plan.target.width,1920);
    plan.observe(narrow);
    assert.deepEqual(plan.target,low);
    plan.observe({...narrow,...link});
    assert.deepEqual(plan.target,plans.balanced);
    plan.select('sharp');
    plan.start(true);
    plan.observe(narrow);
    assert.deepEqual(plan.target,plans.sharp);
    plan.select('auto');
    plan.start(false);
    assert.deepEqual(plan.target,plans.balanced);
});

test('a low-capacity VP8 fallback does not request a pair of avoidable keyframes',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const sample={latency:57,codec:'VP8',loss:0,encodeLoad:.1};
    for(const available of [2.55,2.35,2.82,2.3,2.46,2.55,2.6,2.2]){
        plan.observe({...sample,available:available*1e6});
        assert.equal(plan.target.width,1280);
    }
    for(let i=0;i<6;i++) plan.observe({...sample,available:6_800_000});
    assert.deepEqual(plan.target,plans.balanced);
});

test('a capped remote link can probe beyond twice its initial limit without a premature resize',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const sample={codec:'H264',latency:62,loss:0,available:2_750_000};
    const preview=plan.target;
    plan.observe(sample);
    plan.observe({...sample,loss:.05});
    plan.observe(sample);
    assert.equal(plan.target,preview);
    plan.observe(sample);
    const ramp=plan.target;
    assert.deepEqual(ramp,{...plans.smooth,rate:30,bitrate:2_100_000});
    for(const available of [3.2,3.8,3.1,2.6,2.5,3.9]){
        plan.observe({...sample,available:available*1e6});
        assert.equal(plan.target,ramp);
    }
    plan.observe({...sample,available:3_980_000});
    assert.deepEqual(plan.target,plans.balanced);
    plan.observe({...sample,available:3_300_000});
    assert.deepEqual(plan.target,plans.balanced);
    plan.observe({...sample,available:2_900_000});
    assert.equal(plan.target,ramp);
    plan.observe({...sample,available:2_200_000});
    assert.equal(plan.target,preview);
});

test('an incomplete report and a display switch preserve an established network budget',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const low=plan.target;
    plan.observe({});
    assert.equal(plan.target,low);
    const sample={available:2_850_000,codec:'H264',latency:60};
    plan.observe(sample);
    plan.observe(sample);
    const probing=plan.target;
    plan.observe({...sample,available:undefined});
    assert.equal(plan.target,probing);
    plan.start(false);
    assert.equal(plan.target,probing);
    plan.select('balanced');
    plan.start(true);
    assert.deepEqual(plan.target,plans.balanced);
});

test('AV1 warms up at 30 fps and probes higher bandwidth without resizing a busy screen',()=>{
    const plan=new EncoderPlan();
    const base={codec:'AV1',latency:56,encodeLoad:.1,loss:0,width:1280,bitrate:90_000};
    const rates=(input:number[])=>input.map(mbps=>{
        plan.observe({...base,available:mbps*1e6});
        return [plan.target.width,plan.target.bitrate/1e6];
    });
    plan.start(true);
    assert.equal(plan.target.rate,30);
    assert.deepEqual(rates([2.6,2.65,2.75,2.81,3.5,4,4.25,4.55,4.37]),[
        [1280,1.4],[1280,1.4],[1280,1.4],[1280,2.1],[1280,2.1],
        [1280,2.8],[1280,2.8],[1280,2.8],[1280,2.8]
    ]);
    assert.deepEqual(rates([5,5.5,3.7,4.8,3.6,3.6,2.4]),[
        [1280,2.8],[1920,4],[1920,4],[1920,4],[1920,4],[1280,2.8],[1280,1.4]
    ]);
});

test('recover motion cadence on an AV1 route with room for 720p but not enough for 1080p',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const link={codec:'AV1',latency:80,loss:0,available:780_000};
    plan.observe(link);
    plan.observe(link);
    assert.equal(plan.current,'smooth');
    for(let i=0;i<5;i++) plan.observe({...link,available:2_180_000});
    assert.equal(plan.current,'balanced');
    assert.equal(plan.target.width,1280);
    assert.equal(plan.target.rate,30);
    plan.select('balanced');
    for(let i=0;i<5;i++) plan.observe(link);
    assert.deepEqual(plan.target,plans.balanced);
});

test('an AV1 upshift waits for a quiet interval without delaying the next downgrade',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const fast={codec:'AV1',latency:65,available:5_450_000,loss:0,bitrate:600_000,encodeLoad:.14};
    for(let i=0;i<9;i++) plan.observe(fast);
    assert.deepEqual(plan.target,{width:1280,height:720,rate:30,bitrate:2_800_000});
    plan.observe({...fast,bitrate:undefined});
    assert.equal(plan.target.width,1280);
    plan.observe({...fast,bitrate:110_000});
    plan.observe({...fast,bitrate:110_000,available:5_250_000});
    assert.equal(plan.target.width,1280);
    plan.observe({...fast,bitrate:110_000,available:5_150_000});
    assert.deepEqual(plan.target,plans.balanced);
    for(let i=0;i<2;i++) plan.observe({...fast,available:2_200_000});
    assert.equal(plan.target.width,1280);
    plan.observe({...fast,bitrate:0,loss:.1});
    assert.equal(plan.target.width,1280);
});

test('AV1 keeps its cadence on short-lived low estimates with a healthy encoder',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const sample={codec:'AV1',latency:94,loss:0,encodeLoad:.12,fps:29,bitrate:460_000};
    for(const available of [2.4,.85,.81,2.2,2.4,.7,1.8]) {
        plan.observe({...sample,available:available*1e6});
        assert.equal(plan.target.rate,30);
    }
    for(let i=0;i<2;i++) plan.observe({...sample,available:2_500_000,encodeLoad:.91});
    assert.equal(plan.target.rate,18);
});

test('sustained AV1 congestion cuts pixels before cutting cadence, with hysteresis',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const tight={codec:'AV1',available:1_360_000,latency:80,fps:14,bitrate:720_000,loss:.01};
    const compact={width:768,height:432,rate:30,bitrate:950_000};
    const warm=plan.target;
    plan.observe(tight);
    assert.equal(plan.target,warm);
    plan.observe({...tight,available:undefined});
    plan.observe(tight);
    assert.equal(plan.target,warm);
    plan.observe(tight);
    assert.deepEqual(plan.target,compact);
    const usable={...tight,fps:29,bitrate:400_000};
    for(const available of [1_760_000,1_810_000,1_630_000,1_400_000,1_850_000]) {
        plan.observe({...usable,available});
        assert.deepEqual(plan.target,compact);
    }
    plan.observe({...usable,available:2_150_000});
    assert.deepEqual(plan.target,{...warm,bitrate:360_000});
    plan.observe({...usable,available:2_150_000});
    assert.equal(plan.target,warm);
    for(let i=0;i<5;i++) plan.observe({...tight,fps:5,bitrate:60_000,available:910_000});
    assert.equal(plan.target,warm);
    for(let i=0;i<5;i++) plan.observe({...tight,codec:'H264'});
    assert.equal(plan.target.width,1280);
});

test('an AV1 CPU or loss downgrade must not enlarge the congested picture',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const s={codec:'AV1',latency:105,available:740_000,fps:11,bitrate:530_000};
    for(let i=0;i<4;i++) plan.observe(s);
    assert.equal(plan.target.width,768);
    assert.equal(plan.target.rate,30);
    for(let i=0;i<2;i++) plan.observe({...s,encodeLoad:.82});
    assert.equal(plan.target.rate,18);
    assert.equal(plan.target.width,768);
    assert.ok(plan.target.bitrate<=950_000);
    plan.select('smooth');
    assert.deepEqual(plan.target,plans.smooth);
    plan.select('auto');
    assert.deepEqual(plan.target,plans.balanced);
});

test('a very slow start with no byte baseline can enter compact mode before a second keyframe',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const sample={codec:'AV1',latency:63,available:710_000,loss:0};
    plan.observe({...sample,fps:5});
    plan.observe({...sample,fps:8,bitrate:430_000});
    assert.deepEqual(plan.target,{width:768,height:432,rate:30,bitrate:950_000});
    for(let i=0;i<4;i++) plan.observe({...sample,fps:26,bitrate:600_000,available:540_000});
    assert.equal(plan.target.rate,30);
    for(let i=0;i<2;i++) plan.observe({...sample,loss:.16,bitrate:530_000,fps:12});
    assert.equal(plan.target.rate,18);
    for(let i=0;i<6;i++) plan.observe({...sample,bitrate:440_000,fps:18,available:1_060_000});
    assert.equal(plan.target.rate,30);
    assert.equal(plan.target.width,768);
});

test('brief throughput swings with a healthy cadence and small losses do not force a resize',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const s={codec:'AV1',latency:75,fps:30,bitrate:670_000,loss:.015};
    for(const available of [2.1,2.3,1.55,1.55,.986,.855,1.89,1.97,2.1]) {
        plan.observe({...s,available:available*1e6});
        assert.equal(plan.target.width,1280);
    }
});

test('a calibrated route tolerates conservative estimates until delivery is impaired',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const steady={codec:'AV1',latency:65,fps:29,loss:0,bitrate:720_000};
    for(const available of [2.4,2.1,2.4,1.21,1.21,.88,.91,.91,1.85,2.02]) {
        plan.observe({...steady,available:available*1e6});
        assert.equal(plan.target.width,1280);
    }
    const impaired={...steady,fps:14,available:372_000,bitrate:387_000};
    plan.observe(impaired);
    assert.equal(plan.target.width,768);
    plan.observe({...impaired,fps:3,available:463_000});
    assert.equal(plan.target.rate,30);
});

test('severe AV1 network pressure gets a smaller frame before slowing the encoder',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const hit={codec:'AV1',latency:95,fps:13,available:620_000};
    plan.observe(hit);
    assert.equal(plan.target.width,768);
    plan.observe({...hit,bitrate:520_000,fps:18,loss:.1});
    assert.equal(plan.target.rate,30);
    plan.observe({...hit,bitrate:520_000,fps:18,loss:.1});
    assert.equal(plan.target.rate,18);
    assert.equal(plan.target.width,768);
});

test('repeated high AV1 estimates during motion cannot skip the preview and jump to sharp',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const report={codec:'AV1',latency:51,available:9_200_000,bitrate:560_000,fps:28};
    for(let i=0;i<8;i++) plan.observe(report);
    assert.equal(plan.target.width,1280);
    assert.equal(plan.current,'balanced');
    plan.observe({...report,available:9_300_000,bitrate:87_000});
    plan.observe({...report,available:9_415_000,bitrate:87_000});
    assert.equal(plan.target.width,1920);
    for(let i=0;i<5;i++) plan.observe(report);
    assert.equal(plan.current,'sharp');
});

test('an AV1 upshift after motion needs two new estimates from quiet intervals',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const busy={codec:'AV1',bitrate:720_000,fps:29,loss:0,latency:65,available:5_200_000};
    for(let i=0;i<6;i++) plan.observe(busy);
    assert.equal(plan.target.width,1280);
    for(let i=0;i<4;i++) {
        plan.observe({...busy,bitrate:90_000});
        assert.equal(plan.target.width,1280);
    }
    plan.observe({...busy,bitrate:90_000,available:5_100_000});
    plan.observe({...busy,bitrate:90_000,available:5_100_000});
    assert.equal(plan.target.width,1280);
    plan.observe({...busy,bitrate:90_000,available:5_180_000});
    assert.equal(plan.target.width,1920);
    // One transient shortfall must not resize, consecutive ones must.
    plan.observe({...busy,available:2_000_000});
    assert.equal(plan.target.width,1920);
    plan.observe({...busy,available:2_000_000});
    assert.equal(plan.target.width,1280);
});

test('a busy interval or a reporting gap invalidates a pending AV1 upshift',()=>{
    const fast={codec:'AV1',fps:29,latency:61,loss:0,bitrate:610_000,available:4_895_000};
    const quiet={...fast,bitrate:81_000,available:5_235_294};
    for(const gap of [fast,{...quiet,bitrate:undefined},{...quiet,available:undefined},
                       {...quiet,loss:.04},{...quiet,latency:214},{...quiet,cpuLimited:true}]) {
        const plan=new EncoderPlan();
        plan.start(true);
        for(let i=0;i<5;i++) plan.observe(fast);
        plan.observe({...quiet,available:fast.available});
        plan.observe(quiet);
        assert.equal(plan.target.width,1280);
        plan.observe(gap);
        plan.observe({...quiet,available:5_137_000});
        assert.equal(plan.target.width,1280);
    }
});

test('a frozen AV1 bandwidth estimate cannot inflate a large keyframe after an uplink drop',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const base={codec:'AV1',fps:28,latency:63,loss:0,bitrate:636_000};
    for(const available of [4_547_929,4_547_929,5_004_000,4_938_000,4_938_000,4_845_176])
        plan.observe({...base,available});
    plan.observe({...base,latency:66,bitrate:81_000,available:4_845_176});
    assert.equal(plan.target.width,1280);
    plan.observe({...base,latency:214,bitrate:550_000,available:281_384});
    assert.ok(plan.target.bitrate<=1_400_000);
});

test('an overloaded full-size AV1 uplink can shed pixels without a second overshoot',()=>{
    const plan=new EncoderPlan();
    const normal={codec:'AV1',fps:28,latency:62,loss:0,available:5_339_200,bitrate:481_000};
    plan.observe(normal);
    assert.equal(plan.target.width,1920);
    plan.observe({...normal,fps:2,latency:237,available:858_115,bitrate:2_987_000});
    assert.deepEqual(plan.target,{width:768,height:432,rate:30,bitrate:950_000});
    plan.observe({...normal,available:1_900_000});
    assert.equal(plan.target.width,768);
    plan.observe({...normal,available:2_500_000});
    assert.equal(plan.target.width,1280);
});

test('two narrow estimates bypass an intermediate resize without reacting to one low sample',()=>{
    const plan=new EncoderPlan();
    const normal={codec:'AV1',fps:28,latency:62,loss:0,available:4_994_222,bitrate:105_000};
    const slow={...normal,available:945_340};
    plan.observe(normal);
    plan.observe(slow);
    assert.equal(plan.target.width,1920);
    plan.observe(normal);
    plan.observe(slow);
    assert.equal(plan.target.width,1920);
    plan.observe(slow);
    assert.equal(plan.target.width,768);
    plan.select('balanced');
    plan.observe(slow);
    assert.equal(plan.target.width,1920);
});

test('missing counters, a good cadence or a small workload cannot trigger the emergency resize',()=>{
    for (const overrides of [{fps:28},{latency:80},{bitrate:undefined},{bitrate:42_000},{fps:undefined}]) {
        const plan=new EncoderPlan();
        plan.observe({codec:'AV1',fps:3,latency:237,loss:0,available:851_000,bitrate:2_986_000,...overrides});
        assert.equal(plan.target.width,1920);
    }
});

test('a short RTT alone cannot raise the AV1 preview above a constrained uplink',()=>{
    const plan=new EncoderPlan();
    plan.start(true);
    const link={codec:'AV1',latency:8,fps:29,loss:0,bitrate:560_000};
    const preview=plan.target;
    for(const available of [2_304_140,2_440_500,2_650_000,2_480_000]) {
        plan.observe({...link,available});
        assert.equal(plan.target,preview);
    }
    for(const available of [2_720_000,3_020_000]) plan.observe({...link,available});
    assert.equal(plan.target.width,1280);
    assert.equal(plan.target.bitrate,2_100_000);
    plan.observe({...link,available:5_560_000,bitrate:20_000});
    assert.deepEqual(plan.target,plans.balanced);
});

test('a low-latency AV1 session can shed pixels before it has to shed frames',()=>{
    const plan=new EncoderPlan();
    const slow={codec:'AV1',latency:12,available:2_230_000,bitrate:950_000,fps:24,loss:0};
    plan.observe(slow);
    assert.deepEqual(plan.target,plans.balanced);
    plan.observe(slow);
    assert.equal(plan.target.width,1280);
    assert.equal(plan.target.rate,30);
    plan.observe({...slow,available:4_240_000});
    assert.equal(plan.target.width,1280);
    plan.observe({...slow,available:5_400_000});
    assert.deepEqual(plan.target,plans.balanced);
});
