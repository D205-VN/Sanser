// Sanser exam guard for macOS. Run by exam_guard.rs through osascript with
// one JSON argument. Prints one JSON object per line on stdout.
ObjC.import('AppKit');
ObjC.import('CoreGraphics');
ObjC.import('Foundation');

function out(value) {
  $.NSFileHandle.fileHandleWithStandardOutput.writeData($(JSON.stringify(value) + '\n').dataUsingEncoding($.NSUTF8StringEncoding));
}
function text(value) { return value && !value.isNil() ? value.js : ''; }
function matchesAny(value, words) {
  var lower = value.toLowerCase();
  for (var i = 0; i < words.length; i += 1) if (lower.indexOf(words[i]) >= 0) return true;
  return false;
}
function matchRegex(value, list) {
  if (!value) return null;
  for (var i = 0; i < list.length; i += 1) {
    var hit = list[i].exec(value);
    if (hit && hit[0]) return hit[0].trim();
  }
  return null;
}
function visibleWindows() {
  // Window names need Screen Recording permission, which exam mode asks for.
  var list = ObjC.castRefToObject($.CGWindowListCopyWindowInfo(1 | 16, 0));
  var items = [];
  for (var i = 0; i < list.count; i += 1) {
    var item = list.objectAtIndex(i);
    if (item.objectForKey('kCGWindowLayer').js !== 0) continue;
    items.push({
      pid: item.objectForKey('kCGWindowOwnerPID').js,
      owner: text(item.objectForKey('kCGWindowOwnerName')),
      title: text(item.objectForKey('kCGWindowName'))
    });
  }
  return items;
}
function frontWindowTitle(pid, windows) {
  for (var i = 0; i < windows.length; i += 1) {
    if (windows[i].pid === pid && windows[i].title) return windows[i].title;
  }
  return '';
}
function runCommand(launchPath, args) {
  try {
    var pipe = $.NSPipe.pipe;
    var task = $.NSTask.alloc.init;
    task.launchPath = launchPath;
    task.arguments = args;
    task.standardOutput = pipe;
    task.standardError = $.NSPipe.pipe;
    task.launch;
    var data = pipe.fileHandleForReading.readDataToEndOfFile;
    task.waitUntilExit;
    var str = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding);
    return text(str);
  } catch (e) { return ''; }
}
function killPid(pid) {
  runCommand('/bin/kill', ['-9', String(pid)]);
}

function run(argv) {
  var config = JSON.parse(argv[0]);
  var allowed = config.allowed.map(function (id) { return id.toLowerCase(); });
  var system = config.system.map(function (id) { return id.toLowerCase(); });
  var terminals = (config.terminalApps || []).map(function (id) { return id.toLowerCase(); });
  var aiCliBins = (config.aiCliBins || []).map(function (id) { return id.toLowerCase(); });
  var self = config.selfId.toLowerCase();
  var sites = config.aiTitles.map(function (source) { return new RegExp(source, 'i'); });
  var aiTermTitles = (config.aiTerminalTitles || []).map(function (source) { return new RegExp(source, 'i'); });
  var aiExtTitles = (config.aiExtTitles || []).map(function (source) { return new RegExp(source, 'i'); });
  var aiCliArgs = (config.aiCliArgs || []).map(function (source) { return new RegExp(source, 'i'); });
  var aiExtProcs = (config.aiExtProcs || []).map(function (source) { return new RegExp(source, 'i'); });
  var cliRuntimes = ['node', 'python', 'python3', 'deno', 'bun', 'bash', 'zsh', 'sh', 'gh'];
  var protectedApps = ['code', 'electron', 'google chrome', 'microsoft edge', 'firefox', 'safari', 'brave browser'];
  var workspace = $.NSWorkspace.sharedWorkspace;
  var myPid = $.NSProcessInfo.processInfo.processIdentifier;
  var lastFront = null, lastTitle = null, tick = 0;

  if (config.blockNetwork) {
    out({ t: 'network', d: 'off' });
    out({ t: 'network-failed', d: 'macOS network block requires Windows client or MDM' });
  } else {
    out({ t: 'network', d: 'off' });
  }
  out({ t: 'ready' });

  while (true) {
    tick += 1;
    // Sanser was closed or killed: stop guarding, or apps stay hidden for good.
    if ($.NSRunningApplication.runningApplicationWithProcessIdentifier(config.selfPid).isNil()) return;

    if (config.blockAi && tick % 6 === 0) {
      var psOut = runCommand('/bin/ps', ['-axo', 'pid=,ppid=,comm=,args=']);
      var lines = psOut.split('\n');
      for (var p = 0; p < lines.length; p += 1) {
        var m = /^\s*(\d+)\s+(\d+)\s+(\S+)\s*(.*)$/.exec(lines[p]);
        if (!m) continue;
        var pid = Number(m[1]), ppid = Number(m[2]), comm = m[3], args = m[4] || '';
        if (!pid || pid === config.selfPid || pid === myPid || ppid === config.selfPid || ppid === myPid) continue;
        var base = comm.split('/').pop().toLowerCase();
        var isProtected = protectedApps.indexOf(base) >= 0;
        if (!isProtected) {
          var extHit = matchRegex(comm + ' ' + args, aiExtProcs);
          if (extHit) {
            killPid(pid);
            out({ t: 'ai-extension', d: base + ' (' + extHit + ')' });
            continue;
          }
        }
        var cliHit = null;
        if (aiCliBins.indexOf(base) >= 0) cliHit = base;
        else if (cliRuntimes.indexOf(base) >= 0 && args) {
          var argMatch = matchRegex(args, aiCliArgs);
          if (argMatch) cliHit = base + ': ' + argMatch.replace(/\s+/g, ' ');
        }
        if (cliHit) {
          killPid(pid);
          out({ t: 'ai-cli', d: cliHit });
        }
      }
    }

    if (config.blockAi && tick % 3 === 0) {
      var apps = workspace.runningApplications;
      for (var i = 0; i < apps.count; i += 1) {
        var app = apps.objectAtIndex(i);
        if (app.activationPolicy !== 0) continue;
        var appId = text(app.bundleIdentifier), appName = text(app.localizedName);
        var lower = appId.toLowerCase();
        if (lower === self || allowed.indexOf(lower) >= 0 || !matchesAny(appId + ' ' + appName, config.aiApps)) continue;
        app.forceTerminate;
        out({ t: 'ai-app', d: appName || appId });
      }
    }

    var windows = config.blockAi ? visibleWindows() : [];
    var front = workspace.frontmostApplication;
    var id = front.isNil() ? '' : text(front.bundleIdentifier);
    var name = front.isNil() ? '' : text(front.localizedName);
    var lowerId = id.toLowerCase();
    if (id !== lastFront) { out({ t: 'front', d: name || id }); lastFront = id; lastTitle = null; }
    var ok = lowerId === '' || lowerId === self || allowed.indexOf(lowerId) >= 0 || system.indexOf(lowerId) >= 0;
    var bringBack = null;
    if (!ok) {
      out({ t: 'left-app', d: name || id });
      front.hide;
      var running = workspace.runningApplications;
      for (var j = 0; j < running.count && !bringBack; j += 1) {
        var candidate = running.objectAtIndex(j);
        if (allowed.indexOf(text(candidate.bundleIdentifier).toLowerCase()) >= 0) bringBack = candidate;
      }
      if (!bringBack) bringBack = $.NSRunningApplication.runningApplicationWithProcessIdentifier(config.selfPid);
    } else if (config.blockAi && lowerId !== self && !front.isNil()) {
      var title = frontWindowTitle(front.processIdentifier, windows);
      if (title && title !== lastTitle) {
        lastTitle = title;
        if (terminals.indexOf(lowerId) >= 0 && matchRegex(title, aiTermTitles)) {
          out({ t: 'ai-cli', d: (name ? name + ': ' : '') + title });
          lastTitle = null;
          front.hide;
          bringBack = $.NSRunningApplication.runningApplicationWithProcessIdentifier(config.selfPid);
        } else if (matchRegex(title, aiExtTitles)) {
          out({ t: 'ai-extension', d: (name ? name + ': ' : '') + title });
          lastTitle = null;
          front.hide;
          bringBack = $.NSRunningApplication.runningApplicationWithProcessIdentifier(config.selfPid);
        } else {
          for (var k = 0; k < sites.length; k += 1) {
            if (sites[k].test(title)) {
              out({ t: 'ai-site', d: (name ? name + ': ' : '') + title });
              lastTitle = null;
              bringBack = $.NSRunningApplication.runningApplicationWithProcessIdentifier(config.selfPid);
              break;
            }
          }
        }
      }
    }
    if (bringBack && !bringBack.isNil()) bringBack.activateWithOptions(3);
    // Spin the run loop so NSWorkspace sees which app is in front now.
    $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(config.intervalMs / 1000));
  }
}
