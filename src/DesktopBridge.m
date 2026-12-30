#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <mach-o/dyld.h>
#import <mach-o/nlist.h>
#import <dlfcn.h>

// Local-only macOS 26. The single-window operation and signature are
// documented by yabai, src/space_manager.c (Åsmund Vikane, MIT).
// Resolve the exact local symbol from SkyLight already loaded in this app.
// No changes to the framework, the Dock, or other processes.
typedef int64_t (*SubmitOperation)(id);
static SubmitOperation resolveSubmit(void) {
    const char *path="/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight";
    const char *name="__ZL54SLSPerformAsynchronousBridgedWindowManagementOperationP47SLSAsynchronousBridgedWindowManagementOperation";
    for(uint32_t i=0;i<_dyld_image_count();++i) {
        if(strcmp(_dyld_get_image_name(i),path)) continue;
        const struct mach_header_64 *header=(const void *)_dyld_get_image_header(i);
        if (!header || header->magic!=MH_MAGIC_64) return NULL;
        intptr_t slide=_dyld_get_image_vmaddr_slide(i);
        const struct segment_command_64 *link=NULL,*text=NULL;
        const struct symtab_command *table=NULL;
        const struct load_command *cmd=(const void *)(header+1);
        for(uint32_t j=0;j<header->ncmds;++j) {
            if(cmd->cmd==LC_SEGMENT_64) {
                const struct segment_command_64 *seg=(const void *)cmd;
                if(!strcmp(seg->segname,SEG_LINKEDIT)) link=seg;
                if(!strcmp(seg->segname,SEG_TEXT)) text=seg;
            }
            if(cmd->cmd==LC_SYMTAB)table=(const void *)cmd;
            cmd=(const void *)((const char *)cmd+cmd->cmdsize);
        }
        if(!link || !text || !table) return NULL;
        uintptr_t base=slide+link->vmaddr-link->fileoff;
        const struct nlist_64 *entries=(const void *)(base+table->symoff);
        const char *names=(const char *)(base+table->stroff);
        for(uint32_t j=0;j<table->nsyms;++j) {
            const struct nlist_64 entry=entries[j];
            if(entry.n_un.n_strx>=table->strsize || (entry.n_type&N_TYPE)!=N_SECT) continue;
            if(entry.n_value<text->vmaddr || entry.n_value>=text->vmaddr+text->vmsize) continue;
            if(!strcmp(names+entry.n_un.n_strx,name))return (SubmitOperation)(slide+entry.n_value);
        }
    }
    return NULL;
}
@interface NSObject (SpaceMove)
- (instancetype)initWithWindows:(NSArray<NSNumber *> *)windows spaceID:(uint64_t)desktop;
@end
int32_t deskMove(uint32_t window, uint64_t desktop) {
    static SubmitOperation submit;
    static Class operation;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        if(NSProcessInfo.processInfo.operatingSystemVersion.majorVersion!=26) return;
        operation=NSClassFromString(@"SLSBridgedMoveWindowsToManagedSpaceOperation");
        if([operation instancesRespondToSelector:@selector(initWithWindows:spaceID:)]) submit=resolveSubmit();
    });
    if(!submit) return 0;
    if(!window || !desktop) return 1;
    id op=[[operation alloc] initWithWindows:@[@((int32_t)window)] spaceID:desktop];
    if(!op) return 0;
    submit(op);
    return 1;
}
