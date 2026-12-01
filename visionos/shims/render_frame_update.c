/* The port's object library holds two files named frame_update.c
 * (src/main/entity/ and src/main/render/). CMake's Xcode generator expects
 * one object per basename and the link fails, so the render one is
 * compiled here under another name. Same file, same flags: no patch. */
#include "../../third_party/parasite-eve-pc/src/main/render/frame_update.c"
