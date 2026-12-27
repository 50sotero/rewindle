// The only action of the backup task and of the Google Drive check task, both of which run with the highest rights and
// without a prompt. It is a native program on purpose. A task's environment is built from the user's profile, which any
// program running as the user can change, and a .NET Framework program loads whatever DLL the profiler variables there
// name (COR_ENABLE_PROFILING, COR_PROFILER, COR_PROFILER_PATH) before its first line runs: with administrator rights
// here. For the same reason this is linked to the static C runtime, loads Windows' own DLLs only, and copies nothing from
// its environment into the programs it starts.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>

#include <bcrypt.h>
#include <objbase.h>
#include <sddl.h>
#include <shlobj.h>

#include <map>
#include <string>

namespace
{
const wchar_t CancelEventPrefix[] = L"Local\\ResticBackuper.Cancel.";
const wchar_t CancelEventSddl[] = L"O:BAG:BAD:P(A;;GA;;;SY)(A;;GA;;;BA)";
const wchar_t GoogleDriveCheckOption[] = L"--google-drive-check";
const wchar_t ExpectedRepositoryIdOption[] = L"--expected-repository-id";

HANDLE activeCancellationEvent = nullptr;

struct OwnedHandle
{
    HANDLE value = nullptr;

    OwnedHandle() = default;
    explicit OwnedHandle(HANDLE handle) : value(handle) {}
    OwnedHandle(const OwnedHandle &) = delete;
    OwnedHandle &operator=(const OwnedHandle &) = delete;
    ~OwnedHandle() { Close(); }

    void Close()
    {
        if (value != nullptr)
        {
            CloseHandle(value);
            value = nullptr;
        }
    }
};

// While this lives, Windows is asked not to sleep on its own: a backup can take hours with nobody at the PC. It wakes
// nothing, leaves the screen alone, and a sleep the person asks for still happens. The request belongs to the thread that
// made it. The Google Drive check asks for itself instead: it waits for hours at times, and then asks on mains power alone.
struct StayAwake
{
    StayAwake() { SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED); }
    StayAwake(const StayAwake &) = delete;
    StayAwake &operator=(const StayAwake &) = delete;
    ~StayAwake() { SetThreadExecutionState(ES_CONTINUOUS); }
};

struct CancellationChannel
{
    OwnedHandle event;
    std::wstring id;
    std::wstring name;
    std::wstring fingerprint;
};

struct OrderedIgnoringCase
{
    bool operator()(const std::wstring &left, const std::wstring &right) const
    {
        return CompareStringOrdinal(left.c_str(), -1, right.c_str(), -1, TRUE) == CSTR_LESS_THAN;
    }
};
typedef std::map<std::wstring, std::wstring, OrderedIgnoringCase> Variables;

static std::wstring SystemDirectory()
{
    wchar_t buffer[MAX_PATH] = {};
    const UINT length = GetSystemDirectoryW(buffer, MAX_PATH);
    return length > 0 && length < MAX_PATH ? std::wstring(buffer, length) : std::wstring();
}

static std::wstring Parent(const std::wstring &path)
{
    const size_t separator = path.find_last_of(L'\\');
    return separator == std::wstring::npos ? std::wstring() : path.substr(0, separator);
}

static std::wstring KnownFolder(REFKNOWNFOLDERID folder)
{
    PWSTR path = nullptr;
    const HRESULT result = SHGetKnownFolderPath(folder, 0, nullptr, &path);
    std::wstring value = SUCCEEDED(result) && path != nullptr ? path : L"";
    CoTaskMemFree(path);
    return value;
}

// The folder this program runs from, without a trailing separator; empty if Windows cannot say.
static std::wstring RuntimeDirectory()
{
    std::wstring buffer(32768, L'\0');
    const DWORD length = GetModuleFileNameW(nullptr, &buffer[0], static_cast<DWORD>(buffer.size()));
    if (length == 0 || length >= buffer.size())
    {
        return std::wstring();
    }
    return Parent(buffer.substr(0, length));
}

static bool IsFile(const std::wstring &path)
{
    const DWORD attributes = GetFileAttributesW(path.c_str());
    return attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

static std::wstring Quote(const std::wstring &value)
{
    std::wstring quoted = L"\"";
    for (const wchar_t item : value)
    {
        if (item == L'"')
        {
            quoted += L'\\';
        }
        quoted += item;
    }
    quoted += L'"';
    return quoted;
}

static bool IsRepositoryId(const wchar_t *value)
{
    if (value == nullptr || wcslen(value) != 64)
    {
        return false;
    }
    for (const wchar_t *item = value; *item != L'\0'; ++item)
    {
        if (!((*item >= L'0' && *item <= L'9') || (*item >= L'a' && *item <= L'f')))
        {
            return false;
        }
    }
    return true;
}

static std::wstring ToEnvironmentBlock(const Variables &variables)
{
    std::wstring block;
    for (const auto &item : variables)
    {
        block += item.first;
        block += L'=';
        block += item.second;
        block += L'\0';
    }
    block += L'\0';
    return block;
}

static Variables NewWindowsVariables()
{
    Variables variables;
    const std::wstring system = SystemDirectory();
    const std::wstring windows = Parent(system);
    variables[L"SystemRoot"] = windows;
    variables[L"windir"] = windows;
    variables[L"SystemDrive"] = windows.substr(0, 2);
    variables[L"ComSpec"] = system + L"\\cmd.exe";
    variables[L"PATH"] = system + L";" + windows + L";" + system + L"\\Wbem;" + system + L"\\WindowsPowerShell\\v1.0";
    variables[L"PATHEXT"] = L".COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC";
    variables[L"OS"] = L"Windows_NT";
    SYSTEM_INFO information = {};
    GetSystemInfo(&information);
    variables[L"NUMBER_OF_PROCESSORS"] = std::to_wstring(information.dwNumberOfProcessors);
    wchar_t architecture[16] = {};
    const DWORD length = GetEnvironmentVariableW(L"PROCESSOR_ARCHITECTURE", architecture, 16);
    if (length > 0 && length < 16 &&
        (wcscmp(architecture, L"AMD64") == 0 || wcscmp(architecture, L"x86") == 0 || wcscmp(architecture, L"ARM64") == 0))
    {
        variables[L"PROCESSOR_ARCHITECTURE"] = architecture;
    }
    return variables;
}

// Nothing is copied from this process's environment. The task runs with the highest rights, but its environment is built
// from the user's profile, which the user can change without approval, and Python, Restic and rclone all read settings
// from it. Every value comes from the Windows API or from this run.
static std::wstring BuildChildEnvironment(const std::wstring &eventName, const std::wstring &channelId,
    const std::wstring &channelFingerprint, DWORD launcherPid, const std::wstring &launcherStartFileTime)
{
    Variables variables = NewWindowsVariables();
    // The engine binds a Google Drive backup to this user's DriveFS cache.
    const std::wstring localAppData = KnownFolder(FOLDERID_LocalAppData);
    if (!localAppData.empty())
    {
        variables[L"LOCALAPPDATA"] = localAppData;
    }
    variables[L"RESTICBACKUPER_CANCEL_EVENT_NAME"] = eventName;
    variables[L"RESTICBACKUPER_CANCEL_CHANNEL_ID"] = channelId;
    variables[L"RESTICBACKUPER_CANCEL_CHANNEL_FINGERPRINT"] = channelFingerprint;
    variables[L"RESTICBACKUPER_LAUNCHER_PID"] = std::to_wstring(launcherPid);
    variables[L"RESTICBACKUPER_LAUNCHER_START_FILETIME"] = launcherStartFileTime;
    return ToEnvironmentBlock(variables);
}

// As for the backup, nothing is copied from this process's environment. Windows PowerShell gets Windows' own values,
// Windows' own module folder and Windows' temporary folder; the check builds the environment of every rclone, Restic and
// Python process it starts itself. Windows PowerShell is a .NET program, so this is also what keeps profiler variables
// away from it.
static std::wstring BuildGoogleDriveCheckEnvironment()
{
    Variables variables = NewWindowsVariables();
    const std::wstring system = SystemDirectory();
    variables[L"PSModulePath"] = system + L"\\WindowsPowerShell\\v1.0\\Modules";
    const std::wstring temporary = Parent(system) + L"\\Temp";
    variables[L"TEMP"] = temporary;
    variables[L"TMP"] = temporary;
    return ToEnvironmentBlock(variables);
}

// Empty when the repository ID is not 64 lowercase hexadecimal digits: it goes on the command line unquoted.
static std::wstring BuildGoogleDriveCheckCommandLine(const std::wstring &powershell, const std::wstring &verifier,
    const std::wstring &config, const std::wstring &cloudVerificationRoot, const std::wstring &expectedRepositoryId)
{
    if (!IsRepositoryId(expectedRepositoryId.c_str()))
    {
        return std::wstring();
    }
    return Quote(powershell)
        + L" -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "
        + Quote(verifier)
        + L" -ConfigPath " + Quote(config)
        + L" -CloudVerificationRoot " + Quote(cloudVerificationRoot)
        + L" -ExpectedRepositoryId " + expectedRepositoryId;
}

static void TerminateAndWait(HANDLE process, UINT exitCode)
{
    TerminateProcess(process, exitCode);
    WaitForSingleObject(process, 10000);
}

static bool WaitForProcessWithMessages(HANDLE process)
{
    for (;;)
    {
        const DWORD result = MsgWaitForMultipleObjectsEx(1, &process, INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
        if (result == WAIT_OBJECT_0)
        {
            return true;
        }
        if (result != WAIT_OBJECT_0 + 1)
        {
            return false;
        }
        MSG message;
        while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE))
        {
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
}

// Starts the program suspended and without a window, puts it in a job that ends with this launcher, and waits for it.
// Returns its exit code, or one of this launcher's own (67 to 73).
static int RunInKillOnCloseJob(const std::wstring &application, std::wstring commandLine, std::wstring environment,
    const std::wstring &currentDirectory)
{
    // Declared before the program's handles, so closed after them: closing this non-inherited handle kills any descendant
    // that survived its direct supervisor.
    OwnedHandle job(CreateJobObjectW(nullptr, nullptr));
    if (job.value == nullptr)
    {
        return 67;
    }

    JOBOBJECT_EXTENDED_LIMIT_INFORMATION information = {};
    information.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!SetInformationJobObject(job.value, JobObjectExtendedLimitInformation, &information, sizeof(information)))
    {
        return 68;
    }

    STARTUPINFOW startup = {};
    startup.cb = sizeof(startup);
    PROCESS_INFORMATION started = {};
    if (!CreateProcessW(application.c_str(), &commandLine[0], nullptr, nullptr, FALSE,
            CREATE_NO_WINDOW | CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT, &environment[0], currentDirectory.c_str(),
            &startup, &started))
    {
        return 69;
    }
    OwnedHandle process(started.hProcess);
    OwnedHandle thread(started.hThread);

    if (!AssignProcessToJobObject(job.value, process.value))
    {
        TerminateAndWait(process.value, 70);
        return 70;
    }
    if (ResumeThread(thread.value) == static_cast<DWORD>(-1))
    {
        TerminateAndWait(process.value, 71);
        return 71;
    }
    thread.Close();

    if (!WaitForProcessWithMessages(process.value))
    {
        TerminateAndWait(process.value, 72);
        return 72;
    }

    DWORD exitCode = 0;
    if (!GetExitCodeProcess(process.value, &exitCode) || exitCode == STILL_ACTIVE)
    {
        TerminateAndWait(process.value, 73);
        return 73;
    }
    return static_cast<int>(exitCode);
}

// The check is a Windows PowerShell script. Task Scheduler used to start powershell.exe itself, and a console program
// started that way opens a console window for a moment, even with -WindowStyle Hidden (with Windows Terminal as the
// default terminal, a whole terminal window). Started from here it never has a window, and ending this launcher ends the
// script with every rclone, Restic and Python process it started.
static int RunGoogleDriveCheck(const std::wstring &runtime, const std::wstring &expectedRepositoryId)
{
    try
    {
        const std::wstring powershell = SystemDirectory() + L"\\WindowsPowerShell\\v1.0\\powershell.exe";
        const std::wstring verifier = runtime + L"\\verify_my_drive_cloud_repository.ps1";
        const std::wstring config = runtime + L"\\backup-config.json";
        if (!IsFile(powershell) || !IsFile(verifier) || !IsFile(config))
        {
            return 66;
        }
        const std::wstring cloudVerificationRoot = KnownFolder(FOLDERID_ProgramData) + L"\\ResticBackuperCloudVerification";
        const std::wstring commandLine = BuildGoogleDriveCheckCommandLine(
            powershell, verifier, config, cloudVerificationRoot, expectedRepositoryId);
        if (commandLine.empty())
        {
            return 64;
        }
        return RunInKillOnCloseJob(powershell, commandLine, BuildGoogleDriveCheckEnvironment(), runtime);
    }
    catch (...)
    {
        // Such as running out of memory: the check could not be started. Every error ends in an exit code.
        return 74;
    }
}

static std::wstring LowerHex(const unsigned char *bytes, size_t count)
{
    static const wchar_t digits[] = L"0123456789abcdef";
    std::wstring value;
    value.reserve(count * 2);
    for (size_t index = 0; index < count; ++index)
    {
        value += digits[bytes[index] >> 4];
        value += digits[bytes[index] & 0x0F];
    }
    return value;
}

// Returns 0, or this launcher's exit code for what went wrong.
static int CreateCancellationChannel(CancellationChannel &channel)
{
    unsigned char random[32];
    if (!BCRYPT_SUCCESS(BCryptGenRandom(nullptr, random, sizeof(random), BCRYPT_USE_SYSTEM_PREFERRED_RNG)))
    {
        return 78;
    }
    channel.id = LowerHex(random, sizeof(random));
    channel.name = CancelEventPrefix + channel.id;

    // The engine checks the SHA-256 of the name's UTF-8 bytes. The name is ASCII.
    std::string bytes;
    for (const wchar_t item : channel.name)
    {
        bytes += static_cast<char>(item);
    }
    unsigned char digest[32];
    if (!BCRYPT_SUCCESS(BCryptHash(BCRYPT_SHA256_ALG_HANDLE, nullptr, 0,
            reinterpret_cast<PUCHAR>(&bytes[0]), static_cast<ULONG>(bytes.size()), digest, sizeof(digest))))
    {
        return 78;
    }
    channel.fingerprint = LowerHex(digest, sizeof(digest));

    PSECURITY_DESCRIPTOR descriptor = nullptr;
    if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(CancelEventSddl, SDDL_REVISION_1, &descriptor, nullptr))
    {
        return 74;
    }
    SECURITY_ATTRIBUTES attributes = { sizeof(attributes), descriptor, FALSE };
    const HANDLE handle = CreateEventW(&attributes, TRUE, FALSE, channel.name.c_str());
    const DWORD error = GetLastError();
    LocalFree(descriptor);
    if (handle == nullptr)
    {
        return 74;
    }
    channel.event.value = handle;
    // The name is new and random, so an event that already has it is not this launcher's.
    return error == ERROR_ALREADY_EXISTS ? 75 : 0;
}

static LRESULT CALLBACK CancellationWindowProcedure(HWND window, UINT message, WPARAM wordParameter, LPARAM longParameter)
{
    if (message == WM_CLOSE)
    {
        if (activeCancellationEvent != nullptr)
        {
            SetEvent(activeCancellationEvent);
        }
        // Task Scheduler's cooperative close becomes the same protected request as the dashboard action. The supervisor
        // remains alive.
        return 0;
    }
    return DefWindowProcW(window, message, wordParameter, longParameter);
}

// A top-level window that is never shown: Task Scheduler asks the task to stop by closing it.
static HWND CreateCancellationWindow(const std::wstring &className)
{
    WNDCLASSEXW windowClass = {};
    windowClass.cbSize = sizeof(windowClass);
    windowClass.hInstance = GetModuleHandleW(nullptr);
    windowClass.lpfnWndProc = CancellationWindowProcedure;
    windowClass.lpszClassName = className.c_str();
    if (RegisterClassExW(&windowClass) == 0)
    {
        return nullptr;
    }
    return CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, className.c_str(), L"", 0, 0, 0, 0, 0, nullptr, nullptr,
        windowClass.hInstance, nullptr);
}

static bool CurrentProcessStartFileTime(std::wstring &value)
{
    FILETIME creation, exitTime, kernelTime, userTime;
    if (!GetProcessTimes(GetCurrentProcess(), &creation, &exitTime, &kernelTime, &userTime))
    {
        return false;
    }
    const ULONGLONG ticks = (static_cast<ULONGLONG>(creation.dwHighDateTime) << 32) | creation.dwLowDateTime;
    value = std::to_wstring(ticks);
    return true;
}
} // namespace

// No arguments: the backup task. "--google-drive-check --expected-repository-id <id>": the nightly Google Drive check task.
int wmain(int argc, wchar_t **argv)
{
    try
    {
        const wchar_t *expectedRepositoryId = nullptr;
        if (argc == 4 && wcscmp(argv[1], GoogleDriveCheckOption) == 0 && wcscmp(argv[2], ExpectedRepositoryIdOption) == 0 &&
            IsRepositoryId(argv[3]))
        {
            expectedRepositoryId = argv[3];
        }
        else if (argc > 1)
        {
            return 64;
        }

        const std::wstring runtime = RuntimeDirectory();
        const std::wstring expectedRuntime = KnownFolder(FOLDERID_ProgramFiles) + L"\\ResticBackuper";
        if (CompareStringOrdinal(runtime.c_str(), -1, expectedRuntime.c_str(), -1, TRUE) != CSTR_EQUAL)
        {
            return 65;
        }

        if (expectedRepositoryId != nullptr)
        {
            return RunGoogleDriveCheck(runtime, expectedRepositoryId);
        }

        const std::wstring python = runtime + L"\\Python\\python.exe";
        const std::wstring backup = runtime + L"\\backup.py";
        const std::wstring config = runtime + L"\\backup-config.json";
        if (!IsFile(python) || !IsFile(backup) || !IsFile(config))
        {
            return 66;
        }

        CancellationChannel channel;
        const int channelError = CreateCancellationChannel(channel);
        if (channelError != 0)
        {
            return channelError;
        }
        activeCancellationEvent = channel.event.value;

        if (CreateCancellationWindow(L"ResticBackuper.TaskLauncher." + channel.id.substr(0, 16)) == nullptr)
        {
            return 77;
        }

        std::wstring startFileTime;
        if (!CurrentProcessStartFileTime(startFileTime))
        {
            return 74;
        }
        const std::wstring environment = BuildChildEnvironment(
            channel.name, channel.id, channel.fingerprint, GetCurrentProcessId(), startFileTime);
        const std::wstring commandLine = Quote(python)
            + L" -I -S -B -u " + Quote(backup)
            + L" --config " + Quote(config)
            + L" --scheduled";
        // Let go only once the job that runs the backup has ended.
        const StayAwake awake;
        // The window, its class and the event go with this process.
        return RunInKillOnCloseJob(python, commandLine, environment, runtime);
    }
    catch (...)
    {
        return 74;
    }
}

#ifdef REWINDLE_LAUNCHER_TEST
// Built only by build.ps1 -TestLibrary, for tests\Test-TaskLauncherCancellation.ps1: the decisions above, callable
// without a program folder or a task. The launcher itself has none of this.
static int CopyOut(const std::wstring &value, wchar_t *buffer, int capacity)
{
    const int length = static_cast<int>(value.size());
    if (length > capacity)
    {
        return -1;
    }
    value.copy(buffer, value.size());
    return length;
}

extern "C" __declspec(dllexport) LRESULT TestWindowClose(HANDLE cancellationEvent)
{
    activeCancellationEvent = cancellationEvent;
    const LRESULT result = CancellationWindowProcedure(nullptr, WM_CLOSE, 0, 0);
    activeCancellationEvent = nullptr;
    return result;
}

extern "C" __declspec(dllexport) int TestChildEnvironment(const wchar_t *eventName, const wchar_t *channelId,
    const wchar_t *channelFingerprint, DWORD launcherPid, const wchar_t *launcherStartFileTime, wchar_t *buffer, int capacity)
{
    return CopyOut(
        BuildChildEnvironment(eventName, channelId, channelFingerprint, launcherPid, launcherStartFileTime), buffer, capacity);
}

extern "C" __declspec(dllexport) int TestGoogleDriveCheckEnvironment(wchar_t *buffer, int capacity)
{
    return CopyOut(BuildGoogleDriveCheckEnvironment(), buffer, capacity);
}

extern "C" __declspec(dllexport) int TestGoogleDriveCheckCommandLine(const wchar_t *powershell, const wchar_t *verifier,
    const wchar_t *config, const wchar_t *cloudVerificationRoot, const wchar_t *expectedRepositoryId, wchar_t *buffer,
    int capacity)
{
    return CopyOut(
        BuildGoogleDriveCheckCommandLine(powershell, verifier, config, cloudVerificationRoot, expectedRepositoryId),
        buffer, capacity);
}

extern "C" __declspec(dllexport) int TestIsRepositoryId(const wchar_t *value)
{
    return IsRepositoryId(value) ? 1 : 0;
}

extern "C" __declspec(dllexport) int TestRunGoogleDriveCheck(const wchar_t *runtime, const wchar_t *expectedRepositoryId)
{
    return RunGoogleDriveCheck(runtime, expectedRepositoryId);
}
#endif
