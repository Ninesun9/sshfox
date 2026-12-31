package main

import (
	"embed"
	"log"
	"os"
	"path/filepath"

	"github.com/wailsapp/wails/v2"
	"github.com/wailsapp/wails/v2/pkg/options"
	"github.com/wailsapp/wails/v2/pkg/options/assetserver"
)

//go:embed all:frontend/dist
var assets embed.FS

func main() {
	base := os.Getenv("SSHFOX_DATA_DIR")
	if base == "" {
		base = os.Getenv("LOCALAPPDATA")
		if base == "" {
			var err error
			base, err = os.UserConfigDir()
			if err != nil {
				log.Fatal(err)
			}
		}
		base = filepath.Join(base, "SSHFox")
	}
	app := NewApp(filepath.Join(base, "hosts.json"))
	err := wails.Run(desktopOptions(app))
	if err != nil {
		log.Fatal(err)
	}
}

func desktopOptions(app *App) *options.App {
	return &options.App{
		Title: "SSHFox", Width: 1440, Height: 900, MinWidth: 1000, MinHeight: 650,
		BackgroundColour: options.NewRGB(16, 20, 26),
		AssetServer:      &assetserver.Options{Assets: assets},
		OnStartup:        app.startup, OnShutdown: app.shutdown,
		Bind: []interface{}{app},
	}
}
