// Print 1 when the Command key goes down and 0 when it comes up, until the
// process that started this one is gone.
ObjC.import("AppKit");
ObjC.bindFunction("getppid", ["int", []]);

function run() {
  const output = $.NSFileHandle.fileHandleWithStandardOutput;
  const command = 1 << 20; // NSEventModifierFlagCommand
  const parent = $.getppid();
  let held = false;
  while ($.getppid() === parent) {
    const now = (Number($.NSEvent.modifierFlags) & command) !== 0;
    if (now !== held) {
      held = now;
      output.writeData($(held ? "1\n" : "0\n").dataUsingEncoding($.NSUTF8StringEncoding));
    }
    delay(0.04);
  }
}
