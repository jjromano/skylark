// QA only: adds a temporary Retina (2x) main display, so window-sizing bugs that
// need one can be reproduced on a Mac with a 1x screen. Uses private
// CoreGraphics API; never linked into the app. Gone when the process exits.
//   clang -fobjc-arc -framework Cocoa -undefined dynamic_lookup Scripts/retina-display.m -o /tmp/retina-display
//   /tmp/retina-display 75 &     # seconds to keep it; then launch Skylark
#import <Cocoa/Cocoa.h>
@interface CGVirtualDisplayDescriptor : NSObject
@property(strong) dispatch_queue_t queue; @property(strong) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh, productID, vendorID, serialNum; @property CGSize sizeInMillimeters;
@property(copy) void (^terminationHandler)(id,id);
@end
@interface CGVirtualDisplayMode : NSObject
-(instancetype)initWithWidth:(unsigned)w height:(unsigned)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property unsigned int hiDPI; @property(strong) NSArray *modes;
@end
@interface CGVirtualDisplay : NSObject
-(instancetype)initWithDescriptor:(id)d; -(BOOL)applySettings:(id)s; @property(readonly) unsigned int displayID;
@end
int main(int c,char**v){@autoreleasepool{
 double secs=atof(v[1]);
 CGVirtualDisplayDescriptor*d=[NSClassFromString(@"CGVirtualDisplayDescriptor") new];
 d.queue=dispatch_get_main_queue(); d.name=@"QA"; d.maxPixelsWide=2940; d.maxPixelsHigh=1912; d.sizeInMillimeters=CGSizeMake(290,189); d.productID=0x1234; d.vendorID=0x3456; d.serialNum=1;
 CGVirtualDisplay*vd=[[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
 CGVirtualDisplaySettings*s=[NSClassFromString(@"CGVirtualDisplaySettings") new]; s.hiDPI=1;
 s.modes=@[[[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:1470 height:956 refreshRate:60]];
 BOOL ok=[vd applySettings:s]; 
 [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:2]];
 CGDirectDisplayID real=CGMainDisplayID(); CGDisplayConfigRef cfg; CGBeginDisplayConfiguration(&cfg);
 CGConfigureDisplayOrigin(cfg,vd.displayID,0,0); CGConfigureDisplayOrigin(cfg,real,1470,0);
 CGError e=CGCompleteDisplayConfiguration(cfg,kCGConfigureForAppOnly);
 [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1]];
 CGDisplayModeRef m=CGDisplayCopyDisplayMode(CGMainDisplayID());
 printf("ok=%d id=%u cfg=%d main=%u pts=%zu px=%zu\n",ok,vd.displayID,e,CGMainDisplayID(),CGDisplayModeGetWidth(m),CGDisplayModeGetPixelWidth(m)); fflush(stdout);
 [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:secs]];
}return 0;}
