using UnrealBuildTool;

public class PacificMenuEditor : ModuleRules
{
    public PacificMenuEditor(ReadOnlyTargetRules Target) : base(Target)
    {
        PrivateDependencyModuleNames.AddRange(new[] {
            "Core", "CoreUObject", "Engine", "UnrealEd", "AssetRegistry", "SlateCore", "Slate",
            "UMG", "UMGEditor", "Kismet", "KismetCompiler"
        });
    }
}
