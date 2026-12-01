const $ = id => document.getElementById(id);
const canvas = $('preview');
const ctx = canvas.getContext('2d', {alpha: false});
const status = message => { $('status').textContent = message; };
const session = new EventSource('session');
const playback = $('playback');
let capture, recording, job, clipURL, movieURL, duration = 0;
let view, zoom, shapes, undone, gesture;
const mosaic = document.createElement('canvas');
const mosaicCtx = mosaic.getContext('2d');
const full = () => ({x: 0, y: 0, w: 1, h: 1});
const clamp = (n, lo, hi) => Math.max(lo, Math.min(hi, n));
const stopTracks = stream => stream?.getTracks().forEach(t => t.stop());
const filename = ext => '简录-' + new Date().toISOString().replace(/[:.]/g, '-') + '.' + ext;

function releaseCapture() {
    const c = capture;
    capture = null;
    if (c) {
        c.reader?.cancel().catch(() => {});
        c.frame?.close();
        c.streams.forEach(stopTracks);
        c.audio?.close();
        c.cameraReader?.cancel().catch(() => {});
        c.camera?.close();
    }
    $('studio').hidden = true;
    $('setup').hidden = false;
    $('result').hidden = !movieURL;
}

function render() {
    const c = capture;
    if (!c?.frame) return;
    const {w, h} = c;
    const region = zoom || view;
    ctx.drawImage(c.frame, region.x*w, region.y*h, region.w*w, region.h*h,
                  0, 0, canvas.width, canvas.height);
    if (c.camera) {
        const radius = Math.min(canvas.width, canvas.height)*$('frameSize').valueAsNumber/100;
        const corner = $('corner').value;
        const x = corner[1] === 'r' ? canvas.width-radius*1.2 : radius*1.2;
        const y = corner[0] === 'b' ? canvas.height-radius*1.2 : radius*1.2;
        const side = Math.min(c.camera.displayWidth,c.camera.displayHeight);
        ctx.save();
        ctx.beginPath();
        if ($('frameShape').value === 'circle') ctx.arc(x,y,radius,0,2*Math.PI);
        else ctx.roundRect(x-radius,y-radius,radius*2,radius*2,$('frameShape').value === 'round' ? radius/3 : 0);
        ctx.clip();
        ctx.drawImage(c.camera,(c.camera.displayWidth-side)/2,(c.camera.displayHeight-side)/2,
                      side,side,x-radius,y-radius,radius*2,radius*2);
        ctx.restore();
    }
    const pixel = point => ({x:(point.x-region.x)*canvas.width/region.w,
                             y:(point.y-region.y)*canvas.height/region.h});
    for (const shape of [...shapes, ...(gesture ? [gesture] : [])]) {
        const first = pixel(shape.points[0]), last = pixel(shape.points.at(-1));
        const dx = last.x-first.x, dy = last.y-first.y;
        const left = Math.min(first.x,last.x), top = Math.min(first.y,last.y);
        const width = Math.abs(dx), height = Math.abs(dy);
        ctx.save();
        ctx.strokeStyle = ctx.fillStyle = shape.color;
        ctx.lineWidth = Math.max(2, c.w/400) * view.w/region.w;
        ctx.lineJoin = ctx.lineCap = 'round';
        ctx.beginPath();
        switch (shape.tool) {
        case 'highlight':
            ctx.globalAlpha = 0.4;
            ctx.lineWidth *= 5;
            // Highlighter and pen share the same stroke.
        case 'pen':
            ctx.moveTo(first.x, first.y);
            for (const point of shape.points) {
                const p = pixel(point);
                ctx.lineTo(p.x, p.y);
            }
            break;
        case 'line':
        case 'arrow':
            ctx.moveTo(first.x, first.y);
            ctx.lineTo(last.x, last.y);
            if (shape.tool === 'arrow') {
                const angle = Math.atan2(dy, dx), size = Math.min(Math.hypot(dx,dy)/2, ctx.lineWidth*5);
                for (const offset of [-0.55,0.55]) {
                    ctx.moveTo(last.x,last.y);
                    ctx.lineTo(last.x-size*Math.cos(angle+offset),last.y-size*Math.sin(angle+offset));
                }
            }
            break;
        case 'ellipse':
            ctx.ellipse(left+width/2,top+height/2,width/2,height/2,0,0,2*Math.PI);
            break;
        case 'text':
            ctx.font = '600 ' + Math.max(16,ctx.lineWidth*6) + 'px "Segoe UI", sans-serif';
            ctx.textBaseline = 'top';
            ctx.fillText(shape.text,first.x,first.y);
            break;
        case 'mosaic':
            if (width >= 1 && height >= 1) {
                mosaic.width = Math.max(1,Math.ceil(width/14));
                mosaic.height = Math.max(1,Math.ceil(height/14));
                mosaicCtx.drawImage(canvas,left,top,width,height,0,0,mosaic.width,mosaic.height);
                ctx.imageSmoothingEnabled = false;
                ctx.drawImage(mosaic,left,top,width,height);
            }
            break;
        default:
            ctx.rect(first.x,first.y,dx,dy);
        }
        ctx.stroke();
        ctx.restore();
    }
    writeComposedFrame();
}

function writeComposedFrame() {
    const r = recording;
    if (r?.rec.state !== 'recording' || r.writer.desiredSize <= 0) return;
    const frame = new VideoFrame(canvas, {timestamp:Math.round(performance.now()*1000)});
    r.writer.write(frame).catch(error => {
        if (recording === r && r.rec.state !== 'inactive') { showError(error); finishRecording(); }
    }).finally(() => frame.close());
}

function resizePreview() {
    canvas.width = Math.max(2, 2*Math.floor(capture.w*view.w/2));
    canvas.height = Math.max(2, 2*Math.floor(capture.h*view.h/2));
    render();
}

function position(e) {
    const rect = canvas.getBoundingClientRect(), region = zoom || view;
    return {x: region.x + region.w*clamp((e.clientX-rect.left)/rect.width, 0, 1),
            y: region.y + region.h*clamp((e.clientY-rect.top)/rect.height, 0, 1)};
}
canvas.onpointerdown = e => {
    const tool = $('tool').value;
    if (tool === 'none' || gesture || !e.isPrimary) return;
    const point = position(e);
    if (tool === 'zoom') {
        zoom = zoom ? null : {x: clamp(point.x-view.w/4, view.x, view.x+view.w/2),
                              y: clamp(point.y-view.h/4, view.y, view.y+view.h/2),
                              w: view.w/2, h: view.h/2};
        render();
        return;
    }
    if (tool === 'text') {
        const text = $('caption').value.trim();
        if (!text) { $('caption').focus(); status('请输入文字，再点击预览放置。'); return; }
        shapes.push({tool, text, color:$('ink').value, points:[point]});
        undone = [];
        render();
        return;
    }
    canvas.setPointerCapture(e.pointerId);
    gesture = {tool, color: tool === 'crop' ? '#89ddd0' : $('ink').value, points:[point]};
};
canvas.onpointermove = e => {
    if (!gesture || !e.isPrimary) return;
    if (!['pen','highlight'].includes(gesture.tool)) gesture.points.length = 1;
    gesture.points.push(position(e));
    render();
};
canvas.onpointerup = e => {
    if (!gesture || !e.isPrimary) return;
    const shape = gesture, a = shape.points[0], b = position(e);
    gesture = null;
    shape.points.push(b);
    if (shape.tool === 'crop') {
        const w = Math.abs(a.x-b.x), h = Math.abs(a.y-b.y);
        if (w*capture.w >= 4 && h*capture.h >= 4) {
            view = {x:Math.min(a.x,b.x), y:Math.min(a.y,b.y), w, h};
            zoom = null;
            resizePreview();
            $('tool').value = 'none';
        }
    } else { shapes.push(shape); undone = []; }
    render();
};
canvas.onpointercancel = () => { gesture = null; render(); };
$('tool').onchange = () => { $('textLabel').hidden = $('tool').value !== 'text'; };
$('undo').onclick = () => { if (shapes.length) undone.push(shapes.pop()); render(); };
$('redo').onclick = () => { if (undone.length) shapes.push(undone.pop()); render(); };
$('reset').onclick = () => { zoom = null; if (!recording) view = full(); resizePreview(); };

function showError(error) {
    const known = {NotAllowedError:'采集授权已取消或被系统拒绝。', NotFoundError:'找不到所选采集设备。',
                   NotReadableError:'无法读取设备，请检查设备是否被占用。'};
    status(known[error.name] || error.message || String(error));
}

async function pump(c, camera = false) {
    const reader = camera ? c.cameraReader : c.reader;
    const field = camera ? 'camera' : 'frame';
    try {
        while (capture === c) {
            const {done, value} = await reader.read();
            if (done) break;
            if (capture !== c) { value.close(); return; }
            c[field]?.close();
            c[field] = value;
            if (!camera) {
                c.w = value.displayWidth;
                c.h = value.displayHeight;
            }
            render();
        }
    } catch (error) {
        if (capture === c) showError(error);
    } finally {
        if (capture === c) endCapture();
    }
}

function endCapture() {
    if (recording) finishRecording();
    else { releaseCapture(); status('采集已结束。'); }
}

function device(id) {
    return $(id).value ? {deviceId:{exact:$(id).value}} : true;
}

async function listDevices() {
    const devices = await navigator.mediaDevices.enumerateDevices();
    for (const [kind,id,name] of [['videoinput','videoDevice','摄像头'],['audioinput','audioDevice','麦克风']]) {
        const select = $(id), previous = select.value;
        select.length = 1;
        for (const d of devices.filter(d => d.kind === kind && d.deviceId)) {
            select.add(new Option(d.label || name+' '+select.length,d.deviceId));
        }
        if ([...select.options].some(o => o.value === previous)) select.value = previous;
    }
}
$('devices').onclick = async () => {
    try {
        await listDevices();
        status('已刷新。首次授权相应设备后，可显示更多设备名称。');
    } catch (error) { showError(error); }
};
listDevices().catch(() => {});
for (const id of ['frameShape','corner','frameSize']) $(id).oninput = render;

async function prepare(still) {
    $('prepare').disabled = $('snapshot').disabled = true;
    const c = {streams:[]};
    capture = c;
    try {
        const cameraOnly = $('source').value === 'camera';
        const source = cameraOnly
            ? await navigator.mediaDevices.getUserMedia({video:device('videoDevice'), audio:!still && $('mic').checked && device('audioDevice')})
            : await navigator.mediaDevices.getDisplayMedia({video:{frameRate:30}, audio:!still && $('systemAudio').checked});
        c.streams.push(source);
        const track = source.getVideoTracks()[0];
        c.reader = new MediaStreamTrackProcessor({track}).readable.getReader();
        const first = await c.reader.read();
        if (first.done) throw Error('采集已结束。');
        c.frame = first.value;
        c.w = c.frame.displayWidth;
        c.h = c.frame.displayHeight;
        if (still) {
            await c.reader.cancel();
            stopTracks(source);
        } else if (!cameraOnly && ($('bubble').checked || $('mic').checked)) {
            const extra = await navigator.mediaDevices.getUserMedia({video:$('bubble').checked && device('videoDevice'), audio:$('mic').checked && device('audioDevice')});
            c.streams.push(extra);
            if ($('bubble').checked) {
                c.cameraReader = new MediaStreamTrackProcessor({track:extra.getVideoTracks()[0]}).readable.getReader();
                const firstCamera = await c.cameraReader.read();
                if (firstCamera.done) throw Error('摄像头采集已结束。');
                c.camera = firstCamera.value;
            }
        }
        if (!still && track.readyState === 'ended') throw Error('采集已结束。');
        view = full(); zoom = gesture = null; shapes = []; undone = [];
        $('textLabel').hidden = true;
        $('tool').value = 'none';
        $('setup').hidden = $('result').hidden = true;
        $('studio').hidden = false;
        $('modeTitle').textContent = still ? '截图编辑' : '录制预览';
        $('record').hidden = still;
        $('cameraOptions').hidden = !c.camera;
        listDevices().catch(() => {});
        $('saveShot').hidden = !still;
        resizePreview();
        if (!still) {
            track.onended = () => { if (capture === c) endCapture(); };
            pump(c);
            if (c.camera) pump(c,true);
        }
        status(still ? '画面已定格，可框选区域或添加标注。' : '可在预览上框选区域。准备好后点击开始录制。');
    } catch (error) {
        releaseCapture();
        showError(error);
    } finally { $('prepare').disabled = $('snapshot').disabled = false; }
}
$('source').onchange = () => {
    $('bubble').disabled = $('systemAudio').disabled = $('source').value === 'camera';
};
$('prepare').onclick = () => prepare(false);
$('snapshot').onclick = () => prepare(true);
$('cancel').onclick = endCapture;
$('saveShot').onclick = () => canvas.toBlob(blob => {
    if (!blob) { status('截图编码失败。'); return; }
    const url = URL.createObjectURL(blob), link = document.createElement('a');
    link.href = url;
    link.download = filename('png');
    link.click();
    setTimeout(() => URL.revokeObjectURL(url), 60000);
    status('已生成 PNG，请查看下载记录。');
});

function newRecorder(stream) {
    const mimeType = ['video/mp4;codecs=avc1.42001E,mp4a.40.2','video/webm;codecs=vp9,opus','video/webm']
        .find(type => MediaRecorder.isTypeSupported(type));
    return new MediaRecorder(stream, mimeType ? {mimeType, videoBitsPerSecond:8000000} : {});
}

function saveLink(id, blob) {
    const url = URL.createObjectURL(blob), link = $(id);
    link.href = url;
    link.download = filename(blob.type.includes('mp4') ? 'mp4' : 'webm');
    link.hidden = false;
    return url;
}

function finishRecording() {
    const r = recording;
    if (!r || r.rec.state === 'inactive') return;
    if (r.rec.state === 'recording') r.elapsed += performance.now()-r.since;
    r.rec.stop();
    $('stop').disabled = $('pause').disabled = true;
}

$('record').onclick = async () => {
    const c = capture;
    $('record').disabled = true;
    let output;
    try {
        const tracks = [];
        const audioTracks = c.streams.flatMap(stream => stream.getAudioTracks());
        if (audioTracks.length > 1) {
            c.audio = new AudioContext();
            const mix = c.audio.createMediaStreamDestination();
            for (const track of audioTracks) c.audio.createMediaStreamSource(new MediaStream([track])).connect(mix);
            await c.audio.resume();
            tracks.push(...mix.stream.getTracks());
        } else tracks.push(...audioTracks);
        output = new MediaStreamTrackGenerator({kind:'video'});
        const rec = newRecorder(new MediaStream([output, ...tracks]));
        const r = {rec, writer:output.writable.getWriter(), since:performance.now(), elapsed:0};
        const chunks = [];
        rec.ondataavailable = e => { if (e.data.size) chunks.push(e.data); };
        rec.onerror = e => showError(e.error);
        rec.onstop = () => {
            recording = null;
            r.writer.close().catch(() => {});
            output.stop();
            releaseCapture();
            $('pause').hidden = $('stop').hidden = true;
            $('pause').disabled = $('stop').disabled = $('cancel').disabled = false;
            $('tool').querySelector('[value=crop]').disabled = false;
            if (!chunks.length) { status('未收到可保存的视频帧。'); return; }
            if (movieURL) URL.revokeObjectURL(movieURL);
            if (clipURL) URL.revokeObjectURL(clipURL);
            $('clip').hidden = true;
            movieURL = saveLink('download', new Blob(chunks, {type:rec.mimeType}));
            playback.src = movieURL;
            duration = r.elapsed/1000;
            $('startTime').value = 0;
            $('endTime').value = Math.max(0.001, duration).toFixed(3);
            $('result').hidden = false;
            status('录制完成，请保存原片或导出选段。');
        };
        rec.start(1000);
        recording = r;
        // A static shared window may not produce another input frame immediately.
        writeComposedFrame();
        $('record').hidden = true;
        $('cancel').disabled = true;
        $('stop').hidden = $('pause').hidden = false;
        $('pause').textContent = '暂停';
        if ($('tool').value === 'crop') $('tool').value = 'none';
        $('tool').querySelector('[value=crop]').disabled = true;
        status('正在录制。可在预览上标注或点击放大。');
    } catch (error) {
        if (recording) finishRecording();
        else { output?.stop(); releaseCapture(); }
        showError(error);
    } finally { $('record').disabled = false; }
};
$('pause').onclick = () => {
    const r = recording;
    if (r.rec.state === 'recording') {
        r.elapsed += performance.now()-r.since;
        r.rec.pause();
        $('pause').textContent = '继续';
        status('已暂停录制。');
    } else {
        r.rec.resume();
        r.since = performance.now();
        $('pause').textContent = '暂停';
        status('正在录制。');
    }
};
$('stop').onclick = finishRecording;

$('trim').onclick = async () => {
    const start = $('startTime').valueAsNumber, end = $('endTime').valueAsNumber;
    if (!(start >= 0 && end > start && end <= duration+0.05)) {
        status('请输入原片时长范围内的起点和终点。'); return;
    }
    let stream, recorder, timer, stopAtEnd;
    const oldTime = playback.currentTime;
    playback.pause();
    playback.controls = false;
    $('prepare').disabled = $('snapshot').disabled = $('trim').disabled = true;
    job = true;
    try {
        if (playback.readyState < 2) throw Error('请等待回放载入后重试。');
        if (Math.abs(playback.currentTime-start) > 0.001) {
            await new Promise((resolve,reject) => {
                const timeout = setTimeout(() => { playback.removeEventListener('seeked', done); reject(Error('定位视频超时。')); }, 10000);
                function done() { clearTimeout(timeout); resolve(); }
                playback.addEventListener('seeked', done, {once:true});
                playback.currentTime = start;
            });
        }
        stream = playback.captureStream();
        recorder = newRecorder(stream);
        const chunks = [];
        recorder.ondataavailable = e => { if (e.data.size) chunks.push(e.data); };
        const stopped = new Promise(resolve => { recorder.onstop = resolve; });
        stopAtEnd = () => { if (recorder.state !== 'inactive') recorder.stop(); };
        playback.addEventListener('ended', stopAtEnd);
        recorder.start();
        await playback.play();
        status('正在按播放速度导出选段，请保持此窗口打开。');
        timer = setInterval(() => { if (playback.currentTime >= end) stopAtEnd(); }, 30);
        await stopped;
        if (!chunks.length) throw Error('选段导出失败。');
        if (clipURL) URL.revokeObjectURL(clipURL);
        clipURL = saveLink('clip', new Blob(chunks, {type:recorder.mimeType}));
        status('选段已生成，点击「保存选段」下载。');
    } catch (error) { showError(error); }
    finally {
        if (recorder?.state === 'recording') recorder.stop();
        clearInterval(timer);
        if (stopAtEnd) playback.removeEventListener('ended', stopAtEnd);
        playback.pause();
        stopTracks(stream);
        playback.currentTime = oldTime;
        playback.controls = true;
        $('prepare').disabled = $('snapshot').disabled = $('trim').disabled = false;
        job = false;
    }
};
window.addEventListener('beforeunload', e => {
    if (recording || job) { e.preventDefault(); e.returnValue = ''; }
});

const loginItem = $('loginItem');
let loginBusy = false;
async function updateLoginItem(method = 'GET') {
    if (loginBusy) return;
    loginBusy = true;
    loginItem.disabled = true;
    try {
        const response = await fetch('login-item', {method});
        if (!response.ok) throw Error(await response.text());
        loginItem.checked = await response.json();
        loginItem.indeterminate = false;
        $('loginMessage').textContent = loginItem.checked
            ? '已添加到当前账户的启动项。如已在 Windows 中禁用，请在「设置 › 应用 › 启动」中启用简录。'
            : '开启后，登录 Windows 时将自动打开此位置的简录。';
    } catch (error) {
        loginItem.indeterminate = true;
        $('loginMessage').textContent = '启动设置读取或保存失败，请重新展开后重试。' + error.message;
    } finally {
        loginItem.disabled = loginItem.indeterminate;
        loginBusy = false;
    }
}
$('startupSettings').ontoggle = () => { if ($('startupSettings').open) updateLoginItem(); };
loginItem.onchange = () => updateLoginItem(loginItem.checked ? 'PUT' : 'DELETE');
