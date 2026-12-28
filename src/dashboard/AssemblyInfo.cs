using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;

// The version attributes are not here: build.ps1 generates them from the repository's VERSION file (obj\AssemblyVersion.g.cs),
// so the executable, its manifest, the web package and the release all carry the one version.
[assembly: AssemblyTitle("Rewindle")]
[assembly: AssemblyDescription("Rewindle verified backup dashboard")]
[assembly: AssemblyCompany("Victor Sotero")]
[assembly: AssemblyProduct("Rewindle")]
[assembly: AssemblyCopyright("Copyright (c) 2026 Victor Sotero")]
[assembly: ComVisible(false)]
[assembly: Guid("ad39e901-72a7-4e51-a9cc-3e0e4f2cb45f")]
// csc does not say which .NET Framework a program targets, and without it the runtime applies the compatibility behavior of
// .NET 4.0: the window would not follow a move between monitors of different scaling, and newer accessibility behavior stays
// off. Declaring 4.8 (the version the installer requires anyway) turns the current behavior on, except for file paths:
// Program.Main keeps those as they were, because the newer path handling leaves a DOS 8.3 short name unexpanded under a
// folder that does not exist yet, and the path guards compare expanded names.
[assembly: TargetFramework(".NETFramework,Version=v4.8", FrameworkDisplayName = ".NET Framework 4.8")]
