using UnrealBuildTool;

public class PacificMenuEditorTarget : TargetRules
{
    public PacificMenuEditorTarget(TargetInfo Target) : base(Target)
    {
        Type = TargetType.Editor;
        DefaultBuildSettings = BuildSettingsVersion.V2;
        ExtraModuleNames.Add("PacificMenuEditor");
    }
}
