#include "BuildLobbyWidgetsCommandlet.h"

#include "AssetRegistry/AssetRegistryModule.h"
#include "Blueprint/UserWidget.h"
#include "Blueprint/WidgetBlueprintGeneratedClass.h"
#include "Blueprint/WidgetTree.h"
#include "Components/Border.h"
#include "Components/Button.h"
#include "Components/CanvasPanel.h"
#include "Components/CanvasPanelSlot.h"
#include "Components/EditableTextBox.h"
#include "Components/HorizontalBox.h"
#include "Components/HorizontalBoxSlot.h"
#include "Components/Image.h"
#include "Components/Overlay.h"
#include "Components/OverlaySlot.h"
#include "Components/ScaleBox.h"
#include "Components/ScrollBox.h"
#include "Components/SizeBox.h"
#include "Components/TextBlock.h"
#include "Components/VerticalBox.h"
#include "Components/VerticalBoxSlot.h"
#include "Kismet2/KismetEditorUtilities.h"
#include "Misc/PackageName.h"
#include "Modules/ModuleManager.h"
#include "Styling/CoreStyle.h"
#include "UObject/Package.h"
#include "WidgetBlueprint.h"

IMPLEMENT_MODULE(FDefaultModuleImpl, PacificMenuEditor)

namespace
{
// Exact native Pacific Drive brochure colors sampled from UMG_SaveLoad_Menu.
const FLinearColor Ink(0.008f, 0.044f, 0.068f, 1.0f);        // deep teal-navy (#072B3B)
const FLinearColor InkMuted(0.008f, 0.044f, 0.068f, 0.78f);
const FLinearColor PaperTint(0.86f, 0.88f, 0.85f, 1.0f);
const FLinearColor FieldTint(0.008f, 0.044f, 0.068f, 0.07f);

UTextBlock* MakeText(UWidgetTree* Tree, FName Name, const TCHAR* Value, int32 Size, bool Bold, FLinearColor Color = Ink)
{
    auto* Widget = Tree->ConstructWidget<UTextBlock>(UTextBlock::StaticClass(), Name);
    Widget->SetText(FText::FromString(Value));
    Widget->SetFont(FCoreStyle::GetDefaultFontStyle(Bold ? "Bold" : "Regular", Size));
    Widget->SetColorAndOpacity(Color);
    return Widget;
}

UWidget* MakeRule(UWidgetTree* Tree, float Height, FLinearColor Color = Ink)
{
    auto* Box = Tree->ConstructWidget<USizeBox>();
    Box->SetHeightOverride(Height);
    auto* Line = Tree->ConstructWidget<UBorder>();
    Line->SetBrushColor(Color);
    Line->SetPadding(FMargin(0));
    Box->SetContent(Line);
    return Box;
}

UVerticalBox* MakeDoubleRule(UWidgetTree* Tree, float TopH = 3.0f, float BotH = 6.0f, float Gap = 3.0f)
{
    auto* Box = Tree->ConstructWidget<UVerticalBox>();
    Box->AddChildToVerticalBox(MakeRule(Tree, TopH, Ink))->SetPadding(FMargin(0, 0, 0, Gap));
    Box->AddChildToVerticalBox(MakeRule(Tree, BotH, Ink));
    return Box;
}

// Section header in exact UMG_SaveLoad_Menu style ("ГАРАЖ": bold ink text + thick ink bar).
UVerticalBox* MakeSectionHeader(UWidgetTree* Tree, FName TextName, FName BarName, const TCHAR* Label, int32 Size = 21)
{
    auto* Box = Tree->ConstructWidget<UVerticalBox>();
    Box->AddChildToVerticalBox(MakeText(Tree, TextName, Label, Size, true, Ink))->SetPadding(FMargin(0, 0, 0, 4));
    auto* BarBox = Tree->ConstructWidget<USizeBox>();
    BarBox->SetHeightOverride(7.0f);
    auto* Bar = Tree->ConstructWidget<UImage>(UImage::StaticClass(), BarName);
    Bar->SetColorAndOpacity(Ink);
    BarBox->SetContent(Bar);
    Box->AddChildToVerticalBox(BarBox);
    return Box;
}

// Dark ink bar container (exact style of the bottom bar in UMG_SaveLoad_Menu: "[Space] Load  [R] Delete  [Tab] Back")
// so native UMG_MainMenu_Booklet_Button_C sits on dark ink with crisp white text!
UBorder* MakeDarkActionBar(UWidgetTree* Tree, FName SlotName, FMargin Pad = FMargin(14, 6, 14, 6))
{
    auto* Bar = Tree->ConstructWidget<UBorder>();
    Bar->SetBrushColor(Ink);
    Bar->SetPadding(Pad);
    auto* Host = Tree->ConstructWidget<UHorizontalBox>(UHorizontalBox::StaticClass(), SlotName);
    Bar->SetContent(Host);
    return Bar;
}

// Open paper container where coopmenu.lua inserts native UMG_MainMenuButton_C / booklet items.
UVerticalBox* MakeLightSlot(UWidgetTree* Tree, FName SlotName)
{
    return Tree->ConstructWidget<UVerticalBox>(UVerticalBox::StaticClass(), SlotName);
}

UVerticalBox* MakeFormInput(UWidgetTree* Tree, FName BoxName)
{
    auto* Wrap = Tree->ConstructWidget<UVerticalBox>();
    auto* Tint = Tree->ConstructWidget<UBorder>();
    Tint->SetBrushColor(FieldTint);
    Tint->SetPadding(FMargin(10, 6, 10, 6));

    auto* Box = Tree->ConstructWidget<UEditableTextBox>(UEditableTextBox::StaticClass(), BoxName);
    FEditableTextBoxStyle Style = Box->WidgetStyle;
    Style.BackgroundImageNormal.DrawAs = ESlateBrushDrawType::NoDrawType;
    Style.BackgroundImageHovered.DrawAs = ESlateBrushDrawType::NoDrawType;
    Style.BackgroundImageFocused.DrawAs = ESlateBrushDrawType::NoDrawType;
    Style.ForegroundColor = FSlateColor(Ink);
    Style.ReadOnlyForegroundColor = FSlateColor(Ink);
    Box->WidgetStyle = Style;
    Tint->SetContent(Box);

    Wrap->AddChildToVerticalBox(Tint);
    Wrap->AddChildToVerticalBox(MakeRule(Tree, 2.0f, Ink));
    return Wrap;
}

UOverlay* MakeNativeBorderHost(UWidgetTree* Tree, FName HostName, UWidget* Inner, FMargin InnerPad = FMargin(28, 22))
{
    auto* Ov = Tree->ConstructWidget<UOverlay>(UOverlay::StaticClass(), HostName);
    auto* Slot = Ov->AddChildToOverlay(Inner);
    Slot->SetHorizontalAlignment(HAlign_Fill);
    Slot->SetVerticalAlignment(VAlign_Fill);
    Slot->SetPadding(InnerPad);
    return Ov;
}

UScaleBox* MakeAspectImage(UWidgetTree* Tree, FName ImgName, FLinearColor Tint = FLinearColor::White)
{
    auto* Scale = Tree->ConstructWidget<UScaleBox>();
    Scale->SetStretch(EStretch::ScaleToFit);
    auto* Img = Tree->ConstructWidget<UImage>(UImage::StaticClass(), ImgName);
    Img->SetColorAndOpacity(Tint);
    Scale->SetContent(Img);
    return Scale;
}

void AddV(UVerticalBox* Col, UWidget* Child, float Bottom = 0.0f, bool Fill = false)
{
    auto* Slot = Col->AddChildToVerticalBox(Child);
    Slot->SetPadding(FMargin(0, 0, 0, Bottom));
    if (Fill)
    {
        FSlateChildSize Sz; Sz.SizeRule = ESlateSizeRule::Fill; Sz.Value = 1.0f;
        Slot->SetSize(Sz);
    }
}

void BuildPlaceholder(UWidgetTree* Tree, FName Name)
{
    Tree->RootWidget = Tree->ConstructWidget<UCanvasPanel>(UCanvasPanel::StaticClass(), Name);
}

// Full-screen Pacific Drive brochure screen matching UMG_SaveLoad_Menu proportions & aspect ratios!
void BuildMultiplayerScreen(UWidgetTree* Tree)
{
    auto* Root = Tree->ConstructWidget<UCanvasPanel>();
    Tree->RootWidget = Root;

    auto* BgFallback = Tree->ConstructWidget<UBorder>();
    BgFallback->SetBrushColor(PaperTint);
    auto* BgSlot = Root->AddChildToCanvas(BgFallback);
    BgSlot->SetAnchors(FAnchors(0, 0, 1, 1));
    BgSlot->SetOffsets(FMargin(0));

    auto* BgImg = Tree->ConstructWidget<UImage>(UImage::StaticClass(), "PTBgPaper");
    BgImg->SetColorAndOpacity(FLinearColor::White);
    auto* BgImgSlot = Root->AddChildToCanvas(BgImg);
    BgImgSlot->SetAnchors(FAnchors(0, 0, 1, 1));
    BgImgSlot->SetOffsets(FMargin(0));

    auto* Frame = Tree->ConstructWidget<UBorder>(UBorder::StaticClass(), "PTCoopFrame");
    Frame->SetBrushColor(FLinearColor::Transparent);
    Frame->SetPadding(FMargin(54, 18, 54, 24));
    auto* FrameSlot = Root->AddChildToCanvas(Frame);
    FrameSlot->SetAnchors(FAnchors(0, 0, 1, 1));
    FrameSlot->SetOffsets(FMargin(0));

    auto* Page = Tree->ConstructWidget<UVerticalBox>();
    Frame->SetContent(Page);

    // --- Brochure Header (matches UMG_SaveLoad_Menu: Explore overlays left side of double rules, PD logo preserves aspect!) ---
    auto* HeaderOv = Tree->ConstructWidget<UOverlay>();
    AddV(Page, HeaderOv, 16.0f);

    auto* RightHeader = Tree->ConstructWidget<UVerticalBox>();
    auto* RHSlot = HeaderOv->AddChildToOverlay(RightHeader);
    RHSlot->SetHorizontalAlignment(HAlign_Fill);
    RHSlot->SetVerticalAlignment(VAlign_Center);
    RHSlot->SetPadding(FMargin(370, 8, 0, 0));

    auto* TitleTxt = MakeText(Tree, "PTTitle", TEXT("CO-OP EXPEDITION  -  OLYMPIC EXCLUSION ZONE"), 18, true, Ink);
    auto* TitleSlot = RightHeader->AddChildToVerticalBox(TitleTxt);
    TitleSlot->SetHorizontalAlignment(HAlign_Right);
    TitleSlot->SetPadding(FMargin(0, 0, 0, 6));

    AddV(RightHeader, MakeDoubleRule(Tree, 3.0f, 5.0f, 3.0f), 10.0f);

    auto* LogoBox = Tree->ConstructWidget<USizeBox>();
    LogoBox->SetHeightOverride(96.0f);
    LogoBox->SetContent(MakeAspectImage(Tree, "PTLogoPD"));
    auto* LogoSlot = RightHeader->AddChildToVerticalBox(LogoBox);
    LogoSlot->SetHorizontalAlignment(HAlign_Right);
    LogoSlot->SetPadding(FMargin(0, 0, 0, 10));

    AddV(RightHeader, MakeDoubleRule(Tree, 5.0f, 3.0f, 3.0f), 0.0f);

    // Explore script logo on the left, preserving exact native aspect ratio and overlapping the rules.
    auto* ExploreBox = Tree->ConstructWidget<USizeBox>();
    ExploreBox->SetHeightOverride(205.0f);
    ExploreBox->SetContent(MakeAspectImage(Tree, "PTLogoExplore"));
    auto* ExploreSlot = HeaderOv->AddChildToOverlay(ExploreBox);
    ExploreSlot->SetHorizontalAlignment(HAlign_Left);
    ExploreSlot->SetVerticalAlignment(VAlign_Center);
    ExploreSlot->SetPadding(FMargin(0, 0, 0, 0));

    // --- 3-Column Transparent Brochure Body ---
    auto* Columns = Tree->ConstructWidget<UHorizontalBox>();
    AddV(Page, Columns, 14.0f, true);

    // LEFT COLUMN: Native rounded UMG_MenuSettingBorder_C ("★ LOCAL GAMES ★")
    auto* LeftBody = Tree->ConstructWidget<UVerticalBox>();
    auto* LanHeaderRow = Tree->ConstructWidget<UHorizontalBox>();
    {
        auto* SLBox = Tree->ConstructWidget<USizeBox>();
        SLBox->SetWidthOverride(22.0f); SLBox->SetHeightOverride(22.0f);
        SLBox->SetContent(MakeAspectImage(Tree, "PTStarL", Ink));
        LanHeaderRow->AddChildToHorizontalBox(SLBox)->SetVerticalAlignment(VAlign_Center);

        auto* HdrSlot = LanHeaderRow->AddChildToHorizontalBox(MakeText(Tree, "PTLanHeader", TEXT("LOCAL GAMES"), 25, true, Ink));
        HdrSlot->SetHorizontalAlignment(HAlign_Center);
        HdrSlot->SetVerticalAlignment(VAlign_Center);
        FSlateChildSize Sz; Sz.SizeRule = ESlateSizeRule::Fill; Sz.Value = 1.0f;
        HdrSlot->SetSize(Sz);

        auto* SRBox = Tree->ConstructWidget<USizeBox>();
        SRBox->SetWidthOverride(22.0f); SRBox->SetHeightOverride(22.0f);
        SRBox->SetContent(MakeAspectImage(Tree, "PTStarR", Ink));
        LanHeaderRow->AddChildToHorizontalBox(SRBox)->SetVerticalAlignment(VAlign_Center);
    }
    AddV(LeftBody, LanHeaderRow, 8.0f);
    AddV(LeftBody, MakeDoubleRule(Tree, 3.0f, 1.5f, 2.0f), 14.0f);
    AddV(LeftBody, MakeText(Tree, "PTLanStatus", TEXT(""), 16, false, InkMuted), 10.0f);
    auto* List = Tree->ConstructWidget<UScrollBox>(UScrollBox::StaticClass(), "PTLanList");
    AddV(LeftBody, List, 0.0f, true);

    auto* LeftCol = Columns->AddChildToHorizontalBox(MakeNativeBorderHost(Tree, "PTLeftFrameHost", LeftBody, FMargin(30, 24)));
    LeftCol->SetPadding(FMargin(0, 0, 28, 0));
    {
        FSlateChildSize Sz; Sz.SizeRule = ESlateSizeRule::Fill; Sz.Value = 1.18f;
        LeftCol->SetSize(Sz);
    }

    // CENTER COLUMN: Direct IP + Callsign + Native Bottom Action Bar (like UMG_SaveLoad_Menu middle column!)
    auto* CenterBody = Tree->ConstructWidget<UVerticalBox>();
    AddV(CenterBody, MakeSectionHeader(Tree, "PTIpLbl", "PTIpBar", TEXT("DIRECT IP CONNECTION"), 21), 12.0f);
    AddV(CenterBody, MakeFormInput(Tree, "PTIpInput"), 10.0f);
    AddV(CenterBody, MakeDarkActionBar(Tree, "PTConnectBar"), 28.0f);

    AddV(CenterBody, MakeSectionHeader(Tree, "PTNickLbl", "PTNickBar", TEXT("CALLSIGN"), 21), 12.0f);
    AddV(CenterBody, MakeFormInput(Tree, "PTNickInput"), 10.0f);
    AddV(CenterBody, MakeDarkActionBar(Tree, "PTSaveNickBar"), 20.0f);

    auto* FeedbackSlot = CenterBody->AddChildToVerticalBox(MakeText(Tree, "PTFeedback", TEXT(""), 16, false, InkMuted));
    {
        FSlateChildSize Sz; Sz.SizeRule = ESlateSizeRule::Fill; Sz.Value = 1.0f;
        FeedbackSlot->SetSize(Sz);
    }

    // Exact replica of UMG_SaveLoad_Menu bottom bar (double rule + slogan + dark navy bar with Back button)!
    AddV(CenterBody, MakeDoubleRule(Tree, 3.0f, 9.0f, 3.0f), 10.0f);
    AddV(CenterBody, MakeText(Tree, "PTFooterBrand", TEXT("DRIVE SAFE IN THE ZONE. STAY TOGETHER."), 16, true, Ink), 10.0f);
    AddV(CenterBody, MakeDarkActionBar(Tree, "PTBottomBar", FMargin(16, 7, 16, 7)), 0.0f);

    auto* CenterCol = Columns->AddChildToHorizontalBox(CenterBody);
    CenterCol->SetPadding(FMargin(0, 10, 28, 0));
    {
        FSlateChildSize Sz; Sz.SizeRule = ESlateSizeRule::Fill; Sz.Value = 1.0f;
        CenterCol->SetSize(Sz);
    }

    // RIGHT COLUMN: Native rounded UMG_MenuSettingBorder_C (Host Lobby)
    auto* RightBody = Tree->ConstructWidget<UVerticalBox>();
    AddV(RightBody, MakeSectionHeader(Tree, "PTHostTitle", "PTHostBar", TEXT("HOST A LOBBY"), 21), 16.0f);
    AddV(RightBody, MakeLightSlot(Tree, "PTHostOptsSlot"), 18.0f);
    AddV(RightBody, MakeDarkActionBar(Tree, "PTHostLaunchBar"), 16.0f);
    auto* RulesTxt = MakeText(Tree, "PTHostNote", TEXT("Choose a save slot next to start your co-op session."), 15, false, InkMuted);
    RulesTxt->SetAutoWrapText(true);
    AddV(RightBody, RulesTxt, 0.0f);

    auto* RightSize = Tree->ConstructWidget<USizeBox>();
    RightSize->SetWidthOverride(400.0f);
    RightSize->SetContent(MakeNativeBorderHost(Tree, "PTRightFrameHost", RightBody, FMargin(26, 22)));
    Columns->AddChildToHorizontalBox(RightSize);
}

// Compact panel injected into native UMG_SaveLoad_Menu.FluffRight when hosting!
void BuildSaveCoopPanel(UWidgetTree* Tree)
{
    auto* Body = Tree->ConstructWidget<UVerticalBox>();
    AddV(Body, MakeSectionHeader(Tree, "PTSaveCoopTitle", "PTSaveBar", TEXT("CO-OP LOBBY"), 21), 12.0f);
    AddV(Body, MakeText(Tree, "PTSaveNickInfo", TEXT(""), 16, true, Ink), 12.0f);
    AddV(Body, MakeLightSlot(Tree, "PTSaveOptsSlot"), 16.0f);
    auto* Hint = MakeText(Tree, "PTSaveCoopHint", TEXT("Select any route on the left to launch the co-op session."), 15, false, InkMuted);
    Hint->SetAutoWrapText(true);
    AddV(Body, Hint, 0.0f);

    Tree->RootWidget = MakeNativeBorderHost(Tree, "PTSaveFrameHost", Body, FMargin(24, 20));
}

bool Generate(const TCHAR* Name)
{
    const FString Path = FString(TEXT("/Game/PacificTogether/Multiplayer/")) + Name;
    UPackage* Package = CreatePackage(*Path);
    auto* Asset = CastChecked<UWidgetBlueprint>(FKismetEditorUtilities::CreateBlueprint(
        UUserWidget::StaticClass(), Package, FName(Name), BPTYPE_Normal,
        UWidgetBlueprint::StaticClass(), UWidgetBlueprintGeneratedClass::StaticClass()));
    if (FCString::Strcmp(Name, TEXT("WBP_MultiplayerEntry")) == 0)
        BuildPlaceholder(Asset->WidgetTree, "PTEntryStub");
    else if (FCString::Strcmp(Name, TEXT("WBP_LobbyRow")) == 0)
        BuildPlaceholder(Asset->WidgetTree, "PTRowStub");
    else if (FCString::Strcmp(Name, TEXT("WBP_SaveCoopPanel")) == 0)
        BuildSaveCoopPanel(Asset->WidgetTree);
    else
        BuildMultiplayerScreen(Asset->WidgetTree);
    Asset->WidgetTree->ForEachWidget([](UWidget* Widget) { Widget->bIsVariable = true; });
    FKismetEditorUtilities::CompileBlueprint(Asset);
    FAssetRegistryModule::AssetCreated(Asset);
    return Asset->Status != BS_Error && UPackage::SavePackage(Package, Asset, RF_Public | RF_Standalone,
        *FPackageName::LongPackageNameToFilename(Path, FPackageName::GetAssetPackageExtension()));
}
}

int32 UBuildLobbyWidgetsCommandlet::Main(const FString&)
{
    return Generate(TEXT("WBP_MultiplayerEntry")) && Generate(TEXT("WBP_Multiplayer"))
        && Generate(TEXT("WBP_LobbyRow")) && Generate(TEXT("WBP_SaveCoopPanel")) ? 0 : 1;
}
