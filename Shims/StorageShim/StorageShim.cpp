// StorageShim.cpp
// Replaces 4J's XCONTENT_DATA / Xbox Live storage APIs with flat-file I/O
// rooted at the UWP app's LocalState folder.
//
// How it works:
//   - The game calls StorageManager methods from 4J_Storage.h
//   - We #define/override those calls via a patched version of the
//     C4JStorage class compiled into the project instead of 4J_Storage.lib
//   - All save data goes to: %LOCALAPPDATA%\Packages\BanditVault.LCE\LocalState\saves\
//
// To use: add StorageShim.cpp to the Minecraft.Client project and
// EXCLUDE 4J_Storage.lib / 4J_Storage_d.lib from the linker.

#include "StorageShim.h"
#include <windows.h>
#include <shlobj.h>
#include <filesystem>
#include <fstream>
#include <vector>
#include <string>

namespace fs = std::filesystem;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

static fs::path GetSavesRoot()
{
    // In a FullTrustProcess, LOCALAPPDATA resolves to the UWP package's
    // LocalState folder automatically on Xbox Dev Mode.
    wchar_t localAppData[MAX_PATH];
    SHGetFolderPathW(nullptr, CSIDL_LOCAL_APPDATA, nullptr, 0, localAppData);
    fs::path root = fs::path(localAppData) / L"LCE" / L"saves";
    fs::create_directories(root);
    return root;
}

static fs::path GetSavePath(const std::string& name)
{
    return GetSavesRoot() / (name + ".bin");
}

// ---------------------------------------------------------------------------
// C4JStorage implementation — flat-file backend
// ---------------------------------------------------------------------------

// Global singleton (matches extern in 4J_Storage.h)
C4JStorage StorageManager;

// Internal save buffer
static std::vector<uint8_t> g_saveBuffer;
static std::string g_currentSaveName = "default";

C4JStorage::C4JStorage() : m_pStringTable(nullptr) {}

void C4JStorage::Tick() {}

// --- MessageBox (stub — no Xbox Live UI available) ---

C4JStorage::EMessageResult C4JStorage::RequestMessageBox(
    UINT, UINT, UINT*, UINT, DWORD, int(*)(LPVOID,int,const EMessageResult), LPVOID, CXuiStringTable*, WCHAR*, DWORD)
{
    return EMessage_ResultAccept;
}

void C4JStorage::CancelMessageBoxRequest() {}

C4JStorage::EMessageResult C4JStorage::GetMessageBoxResult()
{
    return EMessage_ResultAccept;
}

// --- Save device (no-op — no memory unit selection needed) ---

bool C4JStorage::SetSaveDevice(int(*Func)(LPVOID,const bool), LPVOID lpParam, bool)
{
    if (Func) Func(lpParam, true);
    return true;
}

// --- Save game init ---

void C4JStorage::Init(LPCWSTR pwchDefaultSaveName, char*, int, int(*)(LPVOID,const ESavingMessage,int), LPVOID, LPCSTR)
{
    if (pwchDefaultSaveName)
    {
        char narrow[256];
        WideCharToMultiByte(CP_UTF8, 0, pwchDefaultSaveName, -1, narrow, 256, nullptr, nullptr);
        g_currentSaveName = narrow;
    }
}

void C4JStorage::ResetSaveData()
{
    g_saveBuffer.clear();
    g_currentSaveName = "default";
}

void C4JStorage::SetDefaultSaveNameForKeyboardDisplay(LPCWSTR pwchDefaultSaveName)
{
    if (pwchDefaultSaveName)
    {
        char narrow[256];
        WideCharToMultiByte(CP_UTF8, 0, pwchDefaultSaveName, -1, narrow, 256, nullptr, nullptr);
        g_currentSaveName = narrow;
    }
}

void C4JStorage::SetSaveTitle(LPCWSTR pwchDefaultSaveName)
{
    SetDefaultSaveNameForKeyboardDisplay(pwchDefaultSaveName);
}

LPCWSTR C4JStorage::GetSaveTitle() { return L"Minecraft"; }
bool C4JStorage::GetSaveUniqueNumber(INT* piVal) { if (piVal) *piVal = 0; return true; }
bool C4JStorage::GetSaveUniqueFilename(char* pszName) { if (pszName) strcpy_s(pszName, 256, g_currentSaveName.c_str()); return true; }

void C4JStorage::SetSaveDisabled(bool) {}
bool C4JStorage::GetSaveDisabled() { return false; }
void C4JStorage::SetSaveMessageVPosition(float) {}
void C4JStorage::SetSaveDeviceSelected(unsigned int, bool) {}
bool C4JStorage::GetSaveDeviceSelected(unsigned int) { return true; }

// --- Save state machine ---

void C4JStorage::SetState(ESaveGameControlState eState, int(*Func)(LPVOID,const bool), LPVOID lpParam)
{
    if (eState == ESaveGameControl_Save)
    {
        // Actual write happens in SaveSaveData — just signal success
        if (Func) Func(lpParam, true);
    }
}

// --- Save data buffer ---

unsigned int C4JStorage::GetSaveSize() { return static_cast<unsigned int>(g_saveBuffer.size()); }

void C4JStorage::GetSaveData(void* pvData, unsigned int* puiBytes)
{
    if (!pvData || !puiBytes) return;
    *puiBytes = static_cast<unsigned int>(g_saveBuffer.size());
    memcpy(pvData, g_saveBuffer.data(), g_saveBuffer.size());
}

PVOID C4JStorage::AllocateSaveData(unsigned int uiBytes)
{
    g_saveBuffer.resize(uiBytes);
    return g_saveBuffer.data();
}

void C4JStorage::SaveSaveData(unsigned int uiBytes, PBYTE, DWORD, PBYTE, DWORD)
{
    auto path = GetSavePath(g_currentSaveName);
    std::ofstream f(path, std::ios::binary | std::ios::trunc);
    if (f && uiBytes > 0)
        f.write(reinterpret_cast<const char*>(g_saveBuffer.data()), uiBytes);
}

// --- Load / Delete ---

C4JStorage::ELoadGameStatus C4JStorage::DoesSaveExist(bool* pbExists)
{
    if (pbExists) *pbExists = fs::exists(GetSavePath(g_currentSaveName));
    return ELoadGame_Idle;
}

bool C4JStorage::EnoughSpaceForAMinSaveGame() { return true; }

C4JStorage::ELoadGameStatus C4JStorage::LoadSaveData(
    XCONTENT_DATA* pContentData, int(*Func)(LPVOID,const bool), LPVOID lpParam)
{
    // pContentData->szFileName holds the save name on Xbox 360.
    // Re-use it as the filename here.
    std::string name = pContentData ? pContentData->szFileName : g_currentSaveName;
    auto path = GetSavePath(name);

    std::ifstream f(path, std::ios::binary | std::ios::ate);
    if (!f) { if (Func) Func(lpParam, false); return ELoadGame_NoSaves; }

    auto size = static_cast<size_t>(f.tellg());
    f.seekg(0);
    g_saveBuffer.resize(size);
    f.read(reinterpret_cast<char*>(g_saveBuffer.data()), size);
    g_currentSaveName = name;

    if (Func) Func(lpParam, true);
    return ELoadGame_Idle;
}

C4JStorage::EDeleteGameStatus C4JStorage::DeleteSaveData(
    XCONTENT_DATA* pContentData, int(*Func)(LPVOID,const bool), LPVOID lpParam)
{
    std::string name = pContentData ? pContentData->szFileName : g_currentSaveName;
    fs::remove(GetSavePath(name));
    if (Func) Func(lpParam, true);
    return EDeleteGame_Idle;
}

// --- Save enumeration ---

C4JStorage::ESGIStatus C4JStorage::GetSavesInfo(
    int, bool(*Func)(LPVOID, int, CACHEINFOSTRUCT*, int, HRESULT), LPVOID lpParam, char*)
{
    auto root = GetSavesRoot();
    std::vector<fs::path> saves;
    for (auto& entry : fs::directory_iterator(root))
        if (entry.path().extension() == L".bin")
            saves.push_back(entry.path());

    int count = static_cast<int>(saves.size());
    for (int i = 0; i < count; ++i)
    {
        CACHEINFOSTRUCT info = {};
        auto stem = saves[i].stem().string();
        MultiByteToWideChar(CP_UTF8, 0, stem.c_str(), -1, info.wchDisplayName, XCONTENT_MAX_DISPLAYNAME_LENGTH);
        strncpy_s(info.szFileName, stem.c_str(), XCONTENT_MAX_FILENAME_LENGTH);
        if (Func) Func(lpParam, i, &info, count, S_OK);
    }
    return ESGIStatus_Idle;
}

void C4JStorage::GetSaveCacheFileInfo(DWORD, XCONTENT_DATA&) {}
void C4JStorage::GetSaveCacheFileInfo(DWORD, PBYTE*, DWORD*) {}
void C4JStorage::CopySaveDataToNewSave(PBYTE, DWORD, WCHAR*, int(*)(LPVOID,bool), LPVOID) {}

// --- DLC (all stubbed — content bundled in package) ---

void C4JStorage::RegisterMarketplaceCountsCallback(int(*)(LPVOID, DLC_TMS_DETAILS*, int), LPVOID) {}
void C4JStorage::SetDLCPackageRoot(char*) {}

C4JStorage::EDLCStatus C4JStorage::GetDLCOffers(int, int(*)(LPVOID,int,DWORD,int), LPVOID, DWORD)
    { return EDLC_NoOffers; }
DWORD C4JStorage::CancelGetDLCOffers() { return 0; }
void  C4JStorage::ClearDLCOffers() {}
XMARKETPLACE_CURRENCY_CONTENTOFFER_INFO& C4JStorage::GetOffer(DWORD)
    { static XMARKETPLACE_CURRENCY_CONTENTOFFER_INFO dummy{}; return dummy; }
int   C4JStorage::GetOfferCount() { return 0; }
DWORD C4JStorage::InstallOffer(int, uint64_t*, int(*)(LPVOID,int,int), LPVOID, bool) { return 0; }
DWORD C4JStorage::GetAvailableDLCCount(int) { return 0; }

C4JStorage::EDLCStatus C4JStorage::GetInstalledDLC(int, int(*)(LPVOID,int,int), LPVOID)
    { return EDLC_NoInstalledDLC; }
XCONTENT_DATA& C4JStorage::GetDLC(DWORD)
    { static XCONTENT_DATA dummy{}; return dummy; }
DWORD C4JStorage::MountInstalledDLC(int, DWORD, int(*)(LPVOID,int,DWORD,DWORD), LPVOID, LPCSTR) { return 0; }
DWORD C4JStorage::UnmountInstalledDLC(LPCSTR) { return 0; }

// --- TMS (all stubbed) ---

C4JStorage::ETMSStatus C4JStorage::ReadTMSFile(int, eGlobalStorage, eTMS_FileType, WCHAR*,
    BYTE**, DWORD*, int(*)(LPVOID,WCHAR*,int,bool,int), LPVOID, int)
    { return ETMSStatus_Fail; }
bool  C4JStorage::WriteTMSFile(int, eGlobalStorage, WCHAR*, BYTE*, DWORD) { return false; }
bool  C4JStorage::DeleteTMSFile(int, eGlobalStorage, WCHAR*) { return false; }
void  C4JStorage::StoreTMSPathName(WCHAR*) {}

C4JStorage::ETMSStatus C4JStorage::TMSPP_WriteFile(int, eGlobalStorage, eTMS_FILETYPEVAL,
    eTMS_UGCTYPE, CHAR*, CHAR*, DWORD, int(*)(LPVOID,int,int), LPVOID, int)
    { return ETMSStatus_Fail; }
C4JStorage::ETMSStatus C4JStorage::TMSPP_GetUserQuotaInfo(int, TMSCLIENT_CALLBACK, LPVOID, int)
    { return ETMSStatus_Fail; }
C4JStorage::ETMSStatus C4JStorage::TMSPP_ReadFile(int, eGlobalStorage, eTMS_FILETYPEVAL,
    LPCSTR, int(*)(LPVOID,int,int,PTMSPP_FILEDATA,LPCSTR), LPVOID, int)
    { return ETMSStatus_Fail; }
C4JStorage::ETMSStatus C4JStorage::TMSPP_ReadFileList(int, eGlobalStorage, CHAR*,
    int(*)(LPVOID,int,int,PTMSPP_FILE_LIST), LPVOID, int)
    { return ETMSStatus_Fail; }
C4JStorage::ETMSStatus C4JStorage::TMSPP_DeleteFile(int, LPCSTR, eTMS_FILETYPEVAL,
    int(*)(LPVOID,int,int), LPVOID, int)
    { return ETMSStatus_Fail; }
bool C4JStorage::TMSPP_InFileList(eGlobalStorage, int, const std::wstring&) { return false; }
C4JStorage::ETMSStatus C4JStorage::TMSPP_WriteFileWithProgress(int, eGlobalStorage,
    eTMS_FILETYPEVAL, eTMS_UGCTYPE, CHAR*, CHAR*, DWORD,
    int(*)(LPVOID,int,int), LPVOID, int,
    int(*)(LPVOID,float), LPVOID)
    { return ETMSStatus_Fail; }
void C4JStorage::TMSPP_CancelWriteFileWithProgress(int) {}
HRESULT C4JStorage::TMSPP_SetTitleGroupID(LPCSTR) { return S_OK; }

unsigned int C4JStorage::CRC(unsigned char* buf, int len)
{
    // Simple CRC32
    unsigned int crc = 0xFFFFFFFF;
    for (int i = 0; i < len; i++)
    {
        crc ^= buf[i];
        for (int j = 0; j < 8; j++)
            crc = (crc >> 1) ^ (0xEDB88320 & -(int)(crc & 1));
    }
    return ~crc;
}
