import Foundation

/// The EffigyLiveLink Unreal plugin's source. Effigy writes it into
/// <Project>/Plugins/EffigyLiveLink/ when you click Install Live Link Plugin; Unreal compiles it
/// the next time the project opens (a C++ toolchain — Xcode on a Mac — is needed once).
///
/// In Unreal: Window → Live Link → + Source → Effigy. It listens for UDP on port 54321 and shows
/// a subject named after the session ("Effigy" by default) using the Effigy skeleton.
public enum UnrealPlugin {
    public static let folderName = "EffigyLiveLink"

    @discardableResult
    public static func install(projectPath: String) throws -> URL {
        guard let project = UnrealInbox.projectFolder(projectPath) else { throw UnrealInbox.InboxError.noProject }
        let root = project.appendingPathComponent("Plugins/\(folderName)", isDirectory: true)
        for (path, text) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    public static let files: [String: String] = [
        "EffigyLiveLink.uplugin": #"""
{
	"FileVersion": 3,
	"Version": 1,
	"VersionName": "0.1",
	"FriendlyName": "Effigy Live Link",
	"Description": "Receives the fused skeleton from Effigy on your Mac as a Live Link source.",
	"Category": "Animation",
	"CreatedBy": "Effigy",
	"CanContainContent": false,
	"Installed": false,
	"Modules": [
		{ "Name": "EffigyLiveLink", "Type": "Runtime", "LoadingPhase": "PreDefault" }
	],
	"Plugins": [
		{ "Name": "LiveLink", "Enabled": true }
	]
}
"""#,
        "Source/EffigyLiveLink/EffigyLiveLink.Build.cs": #"""
using UnrealBuildTool;

public class EffigyLiveLink : ModuleRules
{
	public EffigyLiveLink(ReadOnlyTargetRules Target) : base(Target)
	{
		PCHUsage = PCHUsageMode.UseExplicitOrSharedPCHs;
		PublicDependencyModuleNames.AddRange(new string[]
		{
			"Core", "CoreUObject", "Engine", "LiveLinkInterface", "Networking", "Sockets"
		});
	}
}
"""#,
        "Source/EffigyLiveLink/Private/EffigyLiveLinkModule.cpp": #"""
#include "Modules/ModuleManager.h"

IMPLEMENT_MODULE(FDefaultModuleImpl, EffigyLiveLink)
"""#,
        "Source/EffigyLiveLink/Private/EffigyLiveLinkSource.h": #"""
#pragma once

#include "CoreMinimal.h"
#include "ILiveLinkSource.h"
#include "HAL/Runnable.h"
#include "HAL/ThreadSafeBool.h"

class FSocket;
class FRunnableThread;
class ILiveLinkClient;

/** Receives Effigy's UDP packets and pushes them to Live Link as an animation subject. */
class FEffigyLiveLinkSource : public ILiveLinkSource, public FRunnable
{
public:
	explicit FEffigyLiveLinkSource(uint16 InPort);
	virtual ~FEffigyLiveLinkSource() override;

	// ILiveLinkSource
	virtual void ReceiveClient(ILiveLinkClient* InClient, FGuid InSourceGuid) override;
	virtual bool IsSourceStillValid() const override;
	virtual bool RequestSourceShutdown() override;
	virtual FText GetSourceType() const override;
	virtual FText GetSourceMachineName() const override;
	virtual FText GetSourceStatus() const override;

	// FRunnable
	virtual uint32 Run() override;
	virtual void Stop() override;

private:
	void Handle(const uint8* Data, int32 Size);
	void Shutdown();

	ILiveLinkClient* Client = nullptr;
	FGuid SourceGuid;
	uint16 Port = 54321;
	FSocket* Socket = nullptr;
	FRunnableThread* Thread = nullptr;
	FThreadSafeBool bStopping = false;
	TMap<FName, int32> KnownSubjects;
	double LastPacketSeconds = 0.0;
};
"""#,
        "Source/EffigyLiveLink/Private/EffigyLiveLinkSource.cpp": #"""
#include "EffigyLiveLinkSource.h"

#include "Common/UdpSocketBuilder.h"
#include "HAL/RunnableThread.h"
#include "ILiveLinkClient.h"
#include "Interfaces/IPv4/IPv4Endpoint.h"
#include "LiveLinkTypes.h"
#include "Roles/LiveLinkAnimationRole.h"
#include "Roles/LiveLinkAnimationTypes.h"
#include "Sockets.h"
#include "SocketSubsystem.h"

#define LOCTEXT_NAMESPACE "EffigyLiveLink"

namespace
{
	struct FReader
	{
		const uint8* Data;
		int32 Size;
		int32 Offset = 0;
		bool bOk = true;

		bool Has(int32 N) { bOk = bOk && Offset + N <= Size; return bOk; }
		uint8 U8() { if (!Has(1)) return 0; return Data[Offset++]; }
		uint16 U16() { if (!Has(2)) return 0; uint16 V; FMemory::Memcpy(&V, Data + Offset, 2); Offset += 2; return V; }
		uint32 U32() { if (!Has(4)) return 0; uint32 V; FMemory::Memcpy(&V, Data + Offset, 4); Offset += 4; return V; }
		float F32() { if (!Has(4)) return 0.f; float V; FMemory::Memcpy(&V, Data + Offset, 4); Offset += 4; return V; }
		double F64() { if (!Has(8)) return 0.0; double V; FMemory::Memcpy(&V, Data + Offset, 8); Offset += 8; return V; }
		FString Str(int32 N)
		{
			if (!Has(N)) return FString();
			FUTF8ToTCHAR Conv(reinterpret_cast<const ANSICHAR*>(Data + Offset), N);
			Offset += N;
			return FString(Conv.Length(), Conv.Get());
		}
	};
}

FEffigyLiveLinkSource::FEffigyLiveLinkSource(uint16 InPort)
	: Port(InPort)
{
}

FEffigyLiveLinkSource::~FEffigyLiveLinkSource()
{
	Shutdown();
}

void FEffigyLiveLinkSource::ReceiveClient(ILiveLinkClient* InClient, FGuid InSourceGuid)
{
	Client = InClient;
	SourceGuid = InSourceGuid;

	FIPv4Endpoint Endpoint(FIPv4Address::Any, Port);
	Socket = FUdpSocketBuilder(TEXT("EffigyLiveLinkSocket"))
		.AsNonBlocking()
		.AsReusable()
		.BoundToEndpoint(Endpoint)
		.WithReceiveBufferSize(2 * 1024 * 1024);

	if (Socket)
	{
		Thread = FRunnableThread::Create(this, TEXT("EffigyLiveLinkReceiver"), 128 * 1024, TPri_AboveNormal);
	}
}

bool FEffigyLiveLinkSource::IsSourceStillValid() const
{
	return Socket != nullptr;
}

bool FEffigyLiveLinkSource::RequestSourceShutdown()
{
	Shutdown();
	return true;
}

void FEffigyLiveLinkSource::Shutdown()
{
	bStopping = true;
	if (Thread)
	{
		Thread->WaitForCompletion();
		delete Thread;
		Thread = nullptr;
	}
	if (Socket)
	{
		Socket->Close();
		ISocketSubsystem::Get(PLATFORM_SOCKETSUBSYSTEM)->DestroySocket(Socket);
		Socket = nullptr;
	}
}

FText FEffigyLiveLinkSource::GetSourceType() const
{
	return LOCTEXT("SourceType", "Effigy");
}

FText FEffigyLiveLinkSource::GetSourceMachineName() const
{
	return FText::FromString(FString::Printf(TEXT("UDP %d"), Port));
}

FText FEffigyLiveLinkSource::GetSourceStatus() const
{
	if (!Socket)
	{
		return LOCTEXT("NoSocket", "Port in use");
	}
	const double Age = FPlatformTime::Seconds() - LastPacketSeconds;
	return Age < 1.0 ? LOCTEXT("Receiving", "Receiving") : LOCTEXT("Waiting", "Waiting for Effigy");
}

void FEffigyLiveLinkSource::Stop()
{
	bStopping = true;
}

uint32 FEffigyLiveLinkSource::Run()
{
	TArray<uint8> Buffer;
	Buffer.SetNumUninitialized(65536);
	while (!bStopping)
	{
		if (!Socket || !Socket->Wait(ESocketWaitConditions::WaitForRead, FTimespan::FromMilliseconds(100)))
		{
			continue;
		}
		uint32 Pending = 0;
		while (!bStopping && Socket->HasPendingData(Pending) && Pending > 0)
		{
			int32 Read = 0;
			if (Socket->Recv(Buffer.GetData(), Buffer.Num(), Read) && Read > 0)
			{
				Handle(Buffer.GetData(), Read);
			}
			else
			{
				break;
			}
		}
	}
	return 0;
}

void FEffigyLiveLinkSource::Handle(const uint8* Data, int32 Size)
{
	if (!Client || Size < 8 || FMemory::Memcmp(Data, "EFLL", 4) != 0)
	{
		return;
	}
	FReader R{Data, Size, 4};
	const uint16 Version = R.U16();
	const uint8 Kind = R.U8();
	const uint8 NameLen = R.U8();
	const FName Subject(*R.Str(NameLen));
	if (!R.bOk || Version != 1)
	{
		return;
	}
	LastPacketSeconds = FPlatformTime::Seconds();
	const FLiveLinkSubjectKey Key(SourceGuid, Subject);

	if (Kind == 1)
	{
		const int32 Count = R.U16();
		if (KnownSubjects.Contains(Subject) && KnownSubjects[Subject] == Count)
		{
			return;
		}
		TArray<FName> Names;
		TArray<int32> Parents;
		for (int32 i = 0; i < Count && R.bOk; ++i)
		{
			const uint8 Len = R.U8();
			Names.Add(FName(*R.Str(Len)));
			Parents.Add(static_cast<int16>(R.U16()));
		}
		if (!R.bOk)
		{
			return;
		}
		FLiveLinkStaticDataStruct StaticData(FLiveLinkSkeletonStaticData::StaticStruct());
		FLiveLinkSkeletonStaticData* Skeleton = StaticData.Cast<FLiveLinkSkeletonStaticData>();
		Skeleton->SetBoneNames(Names);
		Skeleton->SetBoneParents(Parents);
		Client->PushSubjectStaticData_AnyThread(Key, ULiveLinkAnimationRole::StaticClass(), MoveTemp(StaticData));
		KnownSubjects.Add(Subject, Count);
	}
	else if (Kind == 2)
	{
		if (!KnownSubjects.Contains(Subject))
		{
			return; // wait for the skeleton packet (Effigy sends one every second)
		}
		R.U32();  // sequence
		R.F64();  // seconds
		const int32 Count = R.U16();
		if (Count != KnownSubjects[Subject])
		{
			return;
		}
		FLiveLinkFrameDataStruct FrameData(FLiveLinkAnimationFrameData::StaticStruct());
		FLiveLinkAnimationFrameData* Anim = FrameData.Cast<FLiveLinkAnimationFrameData>();
		Anim->Transforms.Reserve(Count);
		for (int32 i = 0; i < Count && R.bOk; ++i)
		{
			const float TX = R.F32(), TY = R.F32(), TZ = R.F32();
			const float QX = R.F32(), QY = R.F32(), QZ = R.F32(), QW = R.F32();
			FQuat Q(QX, QY, QZ, QW);
			Q.Normalize();
			Anim->Transforms.Add(FTransform(Q, FVector(TX, TY, TZ)));
		}
		if (R.bOk)
		{
			Client->PushSubjectFrameData_AnyThread(Key, MoveTemp(FrameData));
		}
	}
}

#undef LOCTEXT_NAMESPACE
"""#,
        "Source/EffigyLiveLink/Private/EffigyLiveLinkSourceFactory.h": #"""
#pragma once

#include "CoreMinimal.h"
#include "LiveLinkSourceFactory.h"
#include "EffigyLiveLinkSourceFactory.generated.h"

/** Adds "Effigy" to the + Source menu in the Live Link panel. */
UCLASS()
class UEffigyLiveLinkSourceFactory : public ULiveLinkSourceFactory
{
	GENERATED_BODY()

public:
	virtual FText GetSourceDisplayName() const override;
	virtual FText GetSourceTooltip() const override;
	virtual EMenuType GetMenuType() const override { return EMenuType::MenuEntry; }
	virtual TSharedPtr<ILiveLinkSource> CreateSource(const FString& ConnectionString) const override;
};
"""#,
        "Source/EffigyLiveLink/Private/EffigyLiveLinkSourceFactory.cpp": #"""
#include "EffigyLiveLinkSourceFactory.h"
#include "EffigyLiveLinkSource.h"

#define LOCTEXT_NAMESPACE "EffigyLiveLink"

FText UEffigyLiveLinkSourceFactory::GetSourceDisplayName() const
{
	return LOCTEXT("DisplayName", "Effigy");
}

FText UEffigyLiveLinkSourceFactory::GetSourceTooltip() const
{
	return LOCTEXT("Tooltip", "Body motion from Effigy on your Mac (UDP port 54321).");
}

TSharedPtr<ILiveLinkSource> UEffigyLiveLinkSourceFactory::CreateSource(const FString& ConnectionString) const
{
	int32 Port = 54321;
	FString Value;
	if (FParse::Value(*ConnectionString, TEXT("Port="), Value))
	{
		Port = FCString::Atoi(*Value);
	}
	return MakeShared<FEffigyLiveLinkSource>(static_cast<uint16>(Port));
}

#undef LOCTEXT_NAMESPACE
"""#
    ]
}
