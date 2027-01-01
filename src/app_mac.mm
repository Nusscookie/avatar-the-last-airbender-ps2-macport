#include "app_mac.h"
#import <AppKit/AppKit.h>

void useAppIcon(const std::string &picture)
{
    NSString *path = @(picture.c_str());
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) path = [NSBundle.mainBundle pathForResource:@"AppIcon" ofType:@"icns"];
    if (NSImage *icon = path ? [[NSImage alloc] initWithContentsOfFile:path] : nil) NSApp.applicationIconImage = icon;
}

void pressCommandKey(char letter)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *c = [NSString stringWithFormat:@"%c", letter];
        NSEvent *e = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:NSEventModifierFlagCommand timestamp:0 windowNumber:0 context:nil
                                    characters:c charactersIgnoringModifiers:c isARepeat:NO keyCode:0];
        if (![NSApp.mainMenu performKeyEquivalent:e]) NSLog(@"no menu item for command-%@ in %@", c, [NSApp.mainMenu.itemArray valueForKey:@"submenu"]); // also works while the app is in the background
    });
}
