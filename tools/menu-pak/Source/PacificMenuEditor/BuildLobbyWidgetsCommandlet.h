#pragma once

#include "Commandlets/Commandlet.h"
#include "BuildLobbyWidgetsCommandlet.generated.h"

UCLASS()
class UBuildLobbyWidgetsCommandlet : public UCommandlet
{
    GENERATED_BODY()

public:
    int32 Main(const FString& Params) override;
};
