![Stalker 2 VR](https://raw.githubusercontent.com/letmein-vr/STALKER2-UEVR/master/screenshots/Stalker2_VR_banner.png)

## **⚠️ IMPORTANT ⚠️**

S.T.A.L.K.E.R. 2: Heart of Chornobyl

Custom UEVR build from releases page required (`UEVR.zip`)!

Inject at the Main Menu, after shader compilation has finished.

The profile's `plugins` folder must contain all the included plugins (see [Included Plugins](#included-plugins)) - they are in the release zip and the launcher.

### **Credits**
Thanks and credits to: Mutar, jbusfield, gwizdek, Holydh and Pande4360, Joeyhodge, Remleo, tarenstrannik, optimumbox as well as Praydog of course.

---
## Installing

### Stalker 2 VR Launcher (recommended)
Download `Stalker2VR_Launcher.exe` from the [latest release](https://github.com/letmein-vr/STALKER2-UEVR/releases/latest) and run it.

* Installs the profile and the matching UEVR build, launches the game (Steam) and injects once you are at the main menu.
* Offers each new release with an **Update** button. Your main options are kept across updates; the previous profile is backed up first.
* The **Gameplay** tab sets the most used options (Hands / IK arms, body and legs, seated play, manual reload, throws, scopes, HUD and more) before you start the game.

### Manual install
1. Download `Stalker2-Win64-Shipping.zip` and `UEVR.zip` from the [latest release](https://github.com/letmein-vr/STALKER2-UEVR/releases/latest).
2. Extract `UEVR.zip` and use that UEVR build.
3. Copy the whole profile into `%APPDATA%\UnrealVRMod\Stalker2-Win64-Shipping`, **including the `plugins` and `data` folders**. When updating, copy the whole profile again.
4. Start the game, wait at the main menu until shader compilation has finished, then inject.

### VR Tutorial
An in-game tutorial covers the controls and features. Raise your **left controller to your eyes and pull the Left Trigger** to open it at the last page you read; the same gesture (or **B**) closes it. It can also be opened from the UEVR menu: **Stalker 2 VR > VR Tutorial**.

---
## Controls

![Stalker 2 VR](https://raw.githubusercontent.com/letmein-vr/STALKER2-UEVR/master/screenshots/Stalker2Controls.png)

* **X / B Swap:** X and B are swapped by default; toggle with **Swap X and B Buttons** in the options menu.

## 🛠 Features

### Physical Controls & Gestures
Perform actions by physically reaching to different parts of your body and squeezing the **Grip** button on the left or right controllers. Every gesture can be toggled in the **Gestures Toggles** menu.

| Action | Body Zone | Hand |
| :--- | :--- | :--- |
| **Primary Weapon** | Right shoulder | Right |
| **Secondary Weapon** | Left shoulder | Right |
| **Sidearm** | Right hip | Right |
| **Knife** | Left hip | Right |
| **Flashlight** | Head | Right |
| **Night Vision** | Head | Left |
| **Inventory** | Right shoulder | Left |
| **Detector** | Right chest | Left |
| **Bolts** | Right chest | Right |
| **Grenades** | Left chest | Right |
| **PDA** | Left chest | Left |
| **Fresh Magazine / Shells / Launcher Grenade (manual reload)** | Left hip | Left |
| **Fire Mode Switch** | On the gun's own switch: hold the grip and move it | Left |
| **Weapon Attachments (default off)** | Left shoulder | Left |

* **Escape / Pause (default off):** Touch the **Right Thumb Rest** and click the **Left Thumbstick**.
* **D-Pad Controls:** Activate using the **Right Controller Thumb Rest** and **Left Thumbstick**. You can change this via usual UEVR Input tab.
* **Leaning:** Enabled via **Left Trigger**. If movement becomes very slow, Lean is likely toggled on!
* **Haptic Feedback:** Controllers vibrate when successfully interacting with a body zone or the flashlight/NVG.
* **Keep Running:** Grabbing weapons, grenades, bolts, the detector or the PDA from your body no longer stops you while you walk or run.
* **Use Things by Hand:** Doors, bodies and items are used by the hand that touches them, with **Grip** or the Interact button. Looking at things still works too. Options: **Use Things by Hand**, its reach, and whether looking still works.
* **Solid Hands (default off):** Empty hands stop at walls, tables and doors instead of passing through, and can knock cans and light boxes about. Works in Hands and IK Arms. Options: **Empty Hands Stop at Walls and Objects**, then **Push Loose Objects** and **Push Strength**.
* **Body Items:** See your grenade, detector, bolt, sidearm, knife and spare magazine on your body at their gesture zones. They hide while climbing and during scripted animations. The sidearm only shows once it has been drawn at least once, and grenades and bolts are only learned from being held.

### VR Selection Wheel
* **Hold the Left Trigger** and the game's weapon wheel opens as a ring at your hand, drawn like the game's own wheel with a section per item that lights up when you point at it. The game slows down while it is open, as usual.
* **Move your hand a little for a weapon** (inner ring), **or further for the outer ring:** quickslots, detector, flashlight, NVG, binoculars, launcher, unarmed and the guitar. **Let go to use it.** Pushing the **Right Thumbstick** also selects: part way = inner ring, all the way = outer ring.
* **Fire mode and ammo type in the centre:** while the wheel is open, press **A** to change the fire mode and **X** to change the ammo type of the weapon in your hands.
* **Grenade type:** point at the grenade and press **X** to switch between your grenade types, as in the flat wheel. The wheel shows the button while you point at the grenade.
* With **Swap X and B** turned off in the options menu, use **B** instead of **X** for both.
* **Options:** Stalker 2 VR Config > **VR Selection Wheel** (on by default): open at the left or right hand, wheel size, hand movement for each ring, circle colour and opacity. Untick it for the game's own flat wheel. Needs the UEVR build from the release.

### Weapon Handling & Combat
* **Aim Down the Barrel:** Shots travel down the weapon's barrel, not from your head (`stalker2_uevr.dll`). The plugin finds the game's aim function by itself, so it should keep working after game patches.
* **Two-Handed Aiming:** Hold the **Left Grip** on the weapon barrel or handle to align shots. Your left hand sits where the game itself holds each weapon (the same spot, angle and finger pose), follows the gun's animations, and moves with foregrips and underbarrel attachments - in both Hands and IK modes. Ships pre-measured for most weapons; a new weapon / attachment combination is measured the first time you hold it still for about 2 seconds. Option: Debug Dev Config > Left Hand Pose Cache > **Use the game's own left grip** (on).
* **Attachments by Hand:** Pick a silencer, sight or under-barrel launcher in the game's selector and it appears in your left hand. Turn a silencer onto the muzzle, put a sight on its rail, push a launcher up under the barrel. Pull the trigger to let the game fit it instead. Option: **Fit Silencers, Sights and Launchers by Hand** (on by default), with snap distances.
* **Fire Mode by Hand:** Hold **Left Grip** on the gun's own fire mode switch and move it; it clicks from mode to mode. Works on 18 guns; others keep the old gesture (left hand just above your right hand). Option: **Fire Mode Switch by Hand** (on by default).
* **Gun Kick:** The gun itself kicks with each shot; your view and aim are not affected. Option: **Gun Kick** (on by default, not used together with Recoil).
* **Weapon Alignment:** Move, turn and tilt the guns in your hand, for one gun or all of them, for example to match a controller stock.
* **Physical Knife Melee:** Swing right controller with knife equipped to melee.
* **Physical Throwing:** Physically throw grenades and bolts by equipping one, holding down **Right Trigger** or **Right Grip** and releasing when you throw. Overarm and underarm both work; the item leaves your hand, follows your throw and bounces off walls and the ground. Grab a grenade from your chest and throw it in one motion; back-to-back throws are queued while the next grenade is equipped. Options under Debug Dev Config > Physical Throws (including an optional aim assist, off by default). Enabled by default; can be toggled off in the options menu.
* **Physical Recoil (default off):** Firing kicks the VR camera upwards.
* **Muzzle Flashes:** Line up with the barrel.
* **Interactive ADS:** Bring your weapon up to your HMD and the aim should automatically enter ADS mode. Lowering your weapon will revert. Beware this is experimental! Disabled by default.

### Manual Reloading
Enabled by default. Turn **Manual Reload** off in the options menu to use the game's reload animation instead: reach to the gun magazine with your left hand and press **Left Grip**, and the hand follows the animation.
* **Magazines:** Reach to the gun magazine with your left hand and press **Left Grip** to eject it. Grab a fresh magazine from the pouch on your left hip and push it into the magwell; release **Left Grip** and it glides home. How close the magazine must be is set with **Insert Distance** (Debug Dev Config > Mag Reload Box Sizes & Offsets).
* **Physical Magazine Drop:** On an empty reload the magazine slides out of the magwell at the angle you hold the gun, then drops to the floor with real physics. A magazine you pull out yourself flies with your hand's motion when you let go. So does a fresh magazine from your hip when you let go of it away from the gun.
* **Learned Hand Poses:** Magazines, shells and rounds sit in your left hand the way the game holds them, with the game's finger pose, learned from each weapon's own reload animation (right-hand reloads are mirrored onto the left hand). Ships pre-learned for most weapons and magazine variants; a reload the mod has not seen yet plays the normal flat-screen animation **once** while it learns. Options in Debug Dev Config > Manual Reload Settings: **Use learned hand poses**, **Re-learn this weapon's reloads / Re-learn all**, and per-magazine grip adjust sliders.
* **Rack to Chamber:** After an empty reload, grab the slide / bolt / charging handle with **Left Grip** and pull it back; grabbed roughly the way the game does, your hand glides onto it with the game's grip. On pistols with the slide locked back you can also press **X** to drop the slide. Can be turned off per weapon type, and the grab distance set with **Rack Grab Radius**, in the options menu.
* **Shotguns:** Grab shells one at a time from your left hip and push them into the loading port.
* **Shell by Shell:** The SPSA, M860 (tube), RAM-2 and Three-Line load one round per insert: take a round from your left hip, bring it to the loading port and let go of **Left Grip**, as often as you want. Pull the trigger to finish early. (The RAM-2 loads two per insert.) Let go of a round away from the gun and it drops to the floor. Turn off **Load Shotgun Shell by Shell** for the old one-insert reload.
* **Manual Bolt:** The bolt of the Three-Line and the M701 is worked by hand after every shot: hold **Left Grip** on the bolt knob, lift, pull back, push forward and turn it down. On the Three-Line the same movement opens the rifle for a reload and closes it afterwards; the M701 keeps its magazine reload. **Manual Bolt** and **Work the bolt after every shot** in the options menu turn it off.
* **Manual Shotgun Pump:** Pump-action shotguns (M860, SPSA) are pumped by hand after every shot: hold the fore-end two-handed, pull it back, then push it forward. The trigger stays blocked until you do, with a haptic click at each end. The spent shell flies out of the port and bounces, and the pump sounds play on your pump. Option: Stalker 2 VR Config > **Manual Shotgun Pump** (on by default).
* **Under-barrel Grenade Launchers:** With the launcher switched in, take a grenade from your **left hip** and load it into the launcher; the launcher stays open while you hold the grenade.
* **Holemaker:** A magazine reload on the attachment's own magazine, then rack its bolt by hand after an empty reload.
* **Rhino Revolver:** Insert the speedloader, then flick your right hand to close the cylinder.

### Items & Binoculars
* **Physical Item Pickup:** Put your left hand on an item in the world and hold **Left Grip** to pick it up; let go to drop it. Dropped items fall and bounce with the speed of your hand, so you can also toss them. Release it over your left shoulder to put it in your inventory (can be turned off in Gestures Toggles).
* **Binoculars:** Both lenses show a magnified view; raise them to your eyes to look through. Click the **Right Thumbstick** to cycle zoom. Your right hand holds them where the game does, with the game's own finger pose.

### Scopes
* **PiP Scopes:** Picture-in-picture scope lenses; can be turned off in the options menu. The scope picture follows the game's own exposure, so it matches the light around you.
* **Activation:** Two-hand the weapon and hold **Right Grip**. The scope appears when within 15cm of your eye.
* **Brightness:** While looking through a PiP scope, rest your thumb on the **Left Thumb Rest** and push the **Right Thumbstick** up for brighter or down for darker (a light push makes fine changes). Saved per scope.
* **Fog:** Scopes and binoculars no longer look through a milky veil. Slider in the options menu: **Fog in scopes and binoculars**.
* **Reflex Scopes:** Enable **Custom Red Dot Reticule** in the options menu (off by default) for a dynamic red dot that moves with your line of sight through the scope (aiming is NOT perfect). Russian tube collimators show a red dot through clear glass that stays on target when your head moves (on by default).

### Immersive Animations & VR Hands
* **Dynamic Grip:** Fingers automatically curl to the unique shape of weapons, bolts, or scanners, and uncurl smoothly when you put an item away or let go of a two-handed grip.
* **Fingers Fit the Item:** When you pick something up, your fingers close on its actual shape: 159 items, from ammo boxes and medkits to bottles, food and guns.
* **Consumables/Ladders/PDA:** VR hands disappear and the full body becomes visible during these animations.
* **VR Hand Shadows:** Enables dynamic shadows for VR Hands (disabled by default).

### Hands, IK Arms, Body & Legs
* **Arms Mode:** Choose between **Hands** (default) and **IK Arms** in the options menu; in IK Arms mode **Show my body and legs** (on by default) lets you look down and see your own suit and legs, walking with you.
* **Items on Your Suit:** With the body shown, your sidearm, knife, grenade, detector, bolt and spare ammo sit on the suit itself, and you grab them from there.
* **Movement (IK Arms):** You walk where you look, and your body turns after your head.
* **Locked Weapons:** In IK modes, weapons and attachments are locked to each hand with zero drift.
* **Positioning:** Sliders in the options menu move the body forward or back and set the shoulder height.

### Menus & Cutscenes
* **Static UI:** Menus, the inventory, trading, NPC conversations, and in-game cutscenes anchor in front of you to prevent head-sway, also after you have turned around in your room.
* **Steady Camera (Hands mode):** Your view no longer moves with breathing or sprinting, and firing no longer turns it to the side. On by default; switch: **Stalker 2: Steady Camera** in UEVR's Camera settings.
* **Note:** Cutscene anchoring can be jarring!
* **2D Cutscene Toggle:** Experimental toggle option for 2D Screen cutscenes (tested on Quest 3 with Virtual Desktop only)
* **Hide HUD:** Option to hide the game HUD.
* **Sitting Experience:** Option that moves the body gesture zones for playing seated.
* **Roomscale Movement:** On by default.

### Cvars Options
* **Cvars:** Tailor your Cvars to your system - includes options for Volumetrics, Shadows, Lighting/Lumen, Foliage/View Distance, DLSS rain/puddle artifacts and eye adaptation

## Included Plugins

All of these ship in the profile's `plugins` folder (release zip and launcher):

* **stalker2_uevr.dll:** Aim down the barrel (source in `src/`).
* **PipelineRefresh.dll:** Required. Fixes DLSS quarter-eye flashing in the right eye. Credit: **Remleo** (https://github.com/Remleo/uevr-plugins/tree/main)
* **XInputFirst.dll:** Fixes missing controller input when another gamepad or input device is detected before UEVR's virtual controller.
* **luakey.dll, uevr_utils.dll, tarray_helper.dll:** Helpers used by the profile's scripts.

## ⚠️ Known Issues ⚠️

* **VR Hands:** Player knockdowns can cause hands to disappear; reset scripts to fix.

---
## Repository

* `artifact/` - the UEVR profile (`Stalker2-Win64-Shipping`): scripts, data (including the learned reload, grip and pump data), plugins and UEVR config. Releases zip this folder.
* `src/` - source of `stalker2_uevr.dll` (aim fix plugin).
* Pushing a version tag makes CI build the plugin, zip `artifact/` and publish it to that tag's release.

### Building the plugin

```
git clone --recursive https://github.com/letmein-vr/STALKER2-UEVR.git
cmake -B build -G "Visual Studio 18 2026" -A x64
cmake --build build --config Release
```

The build copies `stalker2_uevr.dll` into `%APPDATA%\UnrealVRMod\Stalker2-Win64-Shipping\plugins`.
