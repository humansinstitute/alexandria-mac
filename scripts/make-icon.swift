import AppKit
let image = NSImage(size:NSSize(width:1024,height:1024))
image.lockFocus()
NSColor(red:0.19,green:0.13,blue:0.10,alpha:1).setFill(); NSBezierPath(rect:NSRect(x:0,y:0,width:1024,height:1024)).fill()
NSColor(red:0.92,green:0.81,blue:0.60,alpha:1).setFill()
let left = NSBezierPath(); left.move(to:NSPoint(x:190,y:275)); left.line(to:NSPoint(x:480,y:220)); left.line(to:NSPoint(x:480,y:720)); left.curve(to:NSPoint(x:190,y:775),controlPoint1:NSPoint(x:380,y:780),controlPoint2:NSPoint(x:280,y:795)); left.close(); left.fill()
let right = NSBezierPath(); right.move(to:NSPoint(x:544,y:220)); right.line(to:NSPoint(x:834,y:275)); right.line(to:NSPoint(x:834,y:775)); right.curve(to:NSPoint(x:544,y:720),controlPoint1:NSPoint(x:730,y:795),controlPoint2:NSPoint(x:640,y:780)); right.close(); right.fill()
image.unlockFocus()
let data = NSBitmapImageRep(data:image.tiffRepresentation!)!.representation(using:.png,properties:[:])!
try data.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
