#include <string.h>
#include <wchar.h>
#include "raros.hpp"
#include "dll.hpp"

static int CALLBACK onEvent(UINT msg, LPARAM user, LPARAM p1, LPARAM p2) {
    if (msg == UCM_NEEDPASSWORDW) {
        const int *pw = (const int *)user;
        wchar_t *buf = (wchar_t *)p1;
        if (!pw[0] || p2 < 1) return -1;
        LPARAM i = 0;
        for (; pw[i] && i < p2 - 1; i++) buf[i] = (wchar_t)pw[i];
        buf[i] = 0;
    }
    if (msg == UCM_CHANGEVOLUMEW && p2 == RAR_VOL_ASK) return -1; // missing part
    return 1;
}

extern "C" int run_unrar(const char *archive, const char *dest, const int *password) {
    RAROpenArchiveDataEx open;
    memset(&open, 0, sizeof(open));
    open.ArcName = (char *)archive;
    open.OpenMode = RAR_OM_EXTRACT;
    open.Callback = onEvent;
    open.UserData = (LPARAM)password;
    HANDLE h = RAROpenArchiveEx(&open);
    if (!h) return open.OpenResult;
    RARHeaderDataEx header;
    memset(&header, 0, sizeof(header));
    int r;
    while ((r = RARReadHeaderEx(h, &header)) == ERAR_SUCCESS) {
        r = RARProcessFile(h, RAR_EXTRACT, (char *)dest, NULL);
        if (r != ERAR_SUCCESS) break;
    }
    RARCloseArchive(h);
    return r == ERAR_END_ARCHIVE ? 0 : r;
}

extern "C" int unrar_encrypted(const char *archive) {
    RAROpenArchiveDataEx open;
    memset(&open, 0, sizeof(open));
    open.ArcName = (char *)archive;
    open.OpenMode = RAR_OM_LIST;
    HANDLE h = RAROpenArchiveEx(&open);
    if (!h) return open.OpenResult == ERAR_MISSING_PASSWORD || open.OpenResult == ERAR_BAD_PASSWORD;
    RARHeaderDataEx header;
    memset(&header, 0, sizeof(header));
    int found = (open.Flags & ROADF_ENCHEADERS) != 0, r = 0;
    while (!found && (r = RARReadHeaderEx(h, &header)) == ERAR_SUCCESS) {
        found = (header.Flags & RHDF_ENCRYPTED) != 0;
        if (RARProcessFile(h, RAR_SKIP, NULL, NULL)) break;
    }
    RARCloseArchive(h);
    return found || r == ERAR_MISSING_PASSWORD;
}
