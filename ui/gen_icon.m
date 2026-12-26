#import <Cocoa/Cocoa.h>

static NSData *RenderIconPNG(NSInteger px) {
    CGFloat s = (CGFloat)px;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:px
                      pixelsHigh:px
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSDeviceRGBColorSpace
                     bytesPerRow:0
                    bitsPerPixel:0];
    rep.size = NSMakeSize(s, s);

    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:[NSGraphicsContext graphicsContextWithBitmapImageRep:rep]];

    CGFloat inset = s * 0.08;
    NSRect rect = NSMakeRect(inset, inset, s - inset * 2.0, s - inset * 2.0);
    NSBezierPath *bgPath = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:s * 0.22 yRadius:s * 0.22];

    NSColor *c1 = [NSColor colorWithCalibratedRed:0.09 green:0.66 blue:0.46 alpha:1.0];
    NSColor *c2 = [NSColor colorWithCalibratedRed:0.04 green:0.42 blue:0.50 alpha:1.0];
    NSGradient *grad = [[NSGradient alloc] initWithStartingColor:c1 endingColor:c2];
    [grad drawInBezierPath:bgPath angle:-60.0];

    [[NSColor colorWithCalibratedWhite:1.0 alpha:0.24] setStroke];
    bgPath.lineWidth = MAX(1.0, s * 0.015);
    [bgPath stroke];

    NSImageSymbolConfiguration *cupCfg =
        [[NSImageSymbolConfiguration configurationWithPointSize:s * 0.40 weight:NSFontWeightSemibold]
            configurationByApplyingConfiguration:
                [NSImageSymbolConfiguration configurationWithPaletteColors:@[ NSColor.whiteColor ]]];
    NSImage *cup = [[NSImage imageWithSystemSymbolName:@"cup.and.saucer.fill" accessibilityDescription:nil]
        imageWithSymbolConfiguration:cupCfg];
    if (cup) {
        NSSize sz = cup.size;
        NSRect drawRect = NSMakeRect((s - sz.width) / 2.0, (s - sz.height) / 2.0 - s * 0.02, sz.width, sz.height);
        [cup drawInRect:drawRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
    }

    NSColor *amber = [NSColor colorWithCalibratedRed:1.0 green:0.84 blue:0.24 alpha:1.0];
    NSImageSymbolConfiguration *boltCfg =
        [[NSImageSymbolConfiguration configurationWithPointSize:s * 0.20 weight:NSFontWeightBold]
            configurationByApplyingConfiguration:
                [NSImageSymbolConfiguration configurationWithPaletteColors:@[ amber ]]];
    NSImage *bolt = [[NSImage imageWithSystemSymbolName:@"bolt.fill" accessibilityDescription:nil]
        imageWithSymbolConfiguration:boltCfg];
    if (bolt) {
        NSSize bsz = bolt.size;
        NSRect bRect = NSMakeRect(s * 0.70 - bsz.width / 2.0, s * 0.71 - bsz.height / 2.0, bsz.width, bsz.height);
        [bolt drawInRect:bRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
    }

    [NSGraphicsContext restoreGraphicsState];
    return [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *outDir = (argc > 1) ? [NSString stringWithUTF8String:argv[1]] : @"AppIcon.iconset";
        [[NSFileManager defaultManager] createDirectoryAtPath:outDir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];

        struct {
            const char *name;
            NSInteger px;
        } specs[] = {
            {"icon_16x16.png", 16},
            {"icon_16x16@2x.png", 32},
            {"icon_32x32.png", 32},
            {"icon_32x32@2x.png", 64},
            {"icon_128x128.png", 128},
            {"icon_128x128@2x.png", 256},
            {"icon_256x256.png", 256},
            {"icon_256x256@2x.png", 512},
            {"icon_512x512.png", 512},
            {"icon_512x512@2x.png", 1024},
        };

        for (size_t i = 0; i < sizeof(specs) / sizeof(specs[0]); i++) {
            NSData *png = RenderIconPNG(specs[i].px);
            NSString *path = [outDir stringByAppendingPathComponent:[NSString stringWithUTF8String:specs[i].name]];
            if (![png writeToFile:path atomically:YES]) {
                fprintf(stderr, "Failed to write %s\n", path.UTF8String);
                return 1;
            }
        }
        return 0;
    }
}
