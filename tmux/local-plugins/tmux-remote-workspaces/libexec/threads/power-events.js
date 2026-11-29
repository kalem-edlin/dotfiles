#!/usr/bin/osascript -l JavaScript
// Power listener for the thread mirror loop (mirror_loop.py, PowerListener).
//
// Prints one line to stdout per event:
//   ready   once, when the observers are registered
//   sleep   NSWorkspaceWillSleepNotification: the machine is about to sleep
//   wake    NSWorkspaceDidWakeNotification: it woke
//   tick    every RW_POWER_EVENTS_TICK_SECONDS (default 60)
//
// These two notifications need no acknowledgement, so this process can never
// delay sleep (IORegisterForSystemPower would have to acknowledge and can
// hold sleep for up to 30 s; deliberately not used). The loop treats `sleep`
// as best effort: the pass it starts may be cut off by the sleep itself.
//
// The process exits when its stdout is closed: the periodic tick fails to
// write once the reader is gone (EPIPE, or SIGPIPE ends us first). The loop
// also kills it when the loop exits.
//
// RW_POWER_EVENTS_SELFTEST=1 posts a sleep and a wake notification to
// ourselves one second after start (proves the observers and the write path
// without sleeping the machine).

ObjC.import('AppKit');
ObjC.import('Foundation');
ObjC.import('unistd');
ObjC.import('stdlib');

function emit(word) {
  var d = $(word + '\n').dataUsingEncoding($.NSUTF8StringEncoding);
  var n = $.write(1, d.bytes, d.length);
  if (n < 0) {
    $.exit(0);  // stdout is closed: the loop is gone
  }
}

function envNumber(name, dflt) {
  var v = $.NSProcessInfo.processInfo.environment.objectForKey(name);
  if (v && !isNaN(parseFloat(ObjC.unwrap(v)))) {
    return parseFloat(ObjC.unwrap(v));
  }
  return dflt;
}

var center = $.NSWorkspace.sharedWorkspace.notificationCenter;
var sleepObserver = center.addObserverForNameObjectQueueUsingBlock(
  $.NSWorkspaceWillSleepNotification, null, $.NSOperationQueue.mainQueue,
  function (note) { emit('sleep'); });
var wakeObserver = center.addObserverForNameObjectQueueUsingBlock(
  $.NSWorkspaceDidWakeNotification, null, $.NSOperationQueue.mainQueue,
  function (note) { emit('wake'); });

var tick = envNumber('RW_POWER_EVENTS_TICK_SECONDS', 60);
var timer = $.NSTimer.scheduledTimerWithTimeIntervalRepeatsBlock(tick, true,
  function (t) { emit('tick'); });

var selftest = $.NSProcessInfo.processInfo.environment.objectForKey('RW_POWER_EVENTS_SELFTEST');
if (selftest && ObjC.unwrap(selftest) === '1') {
  $.NSTimer.scheduledTimerWithTimeIntervalRepeatsBlock(1, false, function (t) {
    center.postNotificationNameObject($.NSWorkspaceWillSleepNotification, null);
    center.postNotificationNameObject($.NSWorkspaceDidWakeNotification, null);
  });
}

emit('ready');
$.NSRunLoop.currentRunLoop.run;
