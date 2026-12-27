return function(G)
	local Assets = G.Assets
	local ContentProvider = G.ContentProvider
	local Maid = G.Maid
	local RunService = G.RunService
	local Runtime = G.Runtime
	local VideoConfig = G.VideoConfig
	local WindUI = G.WindUI
	local logWarning = G.logWarning
	local window = G.window

	local VideoState = {
		Enabled = true,
		Apply = nil
	}

	local SHEET_PREFIX = "bg2"

	local httpGet = G.Http and G.Http.Get or function(url)
		local ok, body = pcall(game.HttpGet, game, url)

		if ok and type(body) == "string" and body ~= "" then
			return body
		end

		return nil, ok and "empty response" or tostring(body)
	end

	local SHEET_ATTEMPTS = 3
	local SHEET_WORKERS = 4

	local MIN_SHEET_BYTES = 1000
	local MAIN_FRAME_ATTEMPTS = 40
	local WARMUP_FRAMES = 4
	local WARMUP_TIMEOUT = 3
	local VISIBILITY_POLL = 0.5

	local function supportsAssetFiles()
		return type(isfile) == "function"
			and type(readfile) == "function"
			and type(writefile) == "function"
			and type(getcustomasset) == "function"
	end

	local function isValidSheet(data)
		return type(data) == "string" and #data > MIN_SHEET_BYTES
	end

	local function isLayerLoaded(layer)
		local ok, value = pcall(function()
			return layer.IsLoaded
		end)

		return not ok or value
	end

	local function toAsset(fileName)
		local ok, asset = pcall(getcustomasset, fileName)

		if ok and type(asset) == "string" and asset ~= "" then
			return asset
		end

		return nil
	end

	local function loadSheet(index)
		local fileName = Assets.Path(("zenra_%s_sheet_%d.jpg"):format(SHEET_PREFIX, index))

		if isfile(fileName) then
			local asset = toAsset(fileName)

			if asset then
				return asset
			end

			if type(delfile) == "function" then
				pcall(delfile, fileName)
			end
		end

		local url = VideoConfig.BaseUrl .. ("%s_sheet_%d.jpg"):format(SHEET_PREFIX, index)
		local data = httpGet(url, {Attempts = SHEET_ATTEMPTS, Cache = false})

		if not isValidSheet(data) then
			return nil
		end

		pcall(writefile, fileName, data)

		return toAsset(fileName)
	end

	local function createVideoBackground()
		if not supportsAssetFiles() then
			logWarning("Video background skipped: asset storage is not supported.")
			return
		end

		local alive = true
		local assets = {}
		local background, layerA, layerB, mainFrame, playback, playbackConnection
		local playbackMaid = Maid.new()

		local function isRunning()
			return alive and Runtime.Active
		end

		Runtime.OnShutdown(function()
			alive = false
			playbackMaid:Clean()

			if background then
				pcall(background.Destroy, background)
				background = nil
			end
		end)

		local function findMainFrame()
			for _ = 1, MAIN_FRAME_ATTEMPTS do
				if not isRunning() then
					return nil
				end

				local ok, result = pcall(function()
					return window.UIElements.Main
				end)

				if ok and typeof(result) == "Instance" and result:IsA("GuiObject") then
					return result
				end

				task.wait(0.1)
			end

			return nil
		end

		local function createLayer(name)
			local layer = Instance.new("ImageLabel")
			layer.Name = name
			layer.Size = UDim2.fromScale(1, 1)
			layer.Position = UDim2.fromScale(0, 0)
			layer.BackgroundTransparency = 1
			layer.BorderSizePixel = 0
			layer.ZIndex = 0
			layer.ScaleType = Enum.ScaleType.Stretch
			layer.ImageRectSize = Vector2.new(VideoConfig.FrameWidth, VideoConfig.FrameHeight)
			layer.ImageTransparency = VideoConfig.HiddenTransparency
			layer.Parent = background

			local corner = Instance.new("UICorner")
			corner.CornerRadius = UDim.new(0, 16)
			corner.Parent = layer

			return layer
		end

		local function frameOffset(frameIndex)
			return Vector2.new(
				(frameIndex % VideoConfig.Columns) * VideoConfig.FrameWidth,
				math.floor(frameIndex / VideoConfig.Columns) * VideoConfig.FrameHeight
			)
		end

		local function stepWarmup()
			playback.Warmup += 1

			local ready = isLayerLoaded(playback.Current) and isLayerLoaded(playback.Next)
			local timedOut = os.clock() - playback.StartClock > WARMUP_TIMEOUT

			if (playback.Warmup >= WARMUP_FRAMES and ready) or timedOut then
				playback.Ready = true
				playback.StartTime = os.clock() - playback.Elapsed
				playback.Current.ImageTransparency = 0
			end
		end

		local function swapSheet(sheetIndex, offset)
			local nextLayer = playback.Next
			local asset = assets[sheetIndex]

			if not asset then
				return false
			end

			if nextLayer.Image ~= asset then
				nextLayer.Image = asset
			end

			if not isLayerLoaded(nextLayer) then
				return false
			end

			nextLayer.ImageRectOffset = offset
			nextLayer.ImageTransparency = 0
			playback.Current.ImageTransparency = VideoConfig.HiddenTransparency

			playback.Current, playback.Next = nextLayer, playback.Current
			playback.CurrentSheet = sheetIndex
			playback.Next.Image = assets[sheetIndex % VideoConfig.SheetCount + 1]

			return true
		end

		local function updateFrame()
			if not isRunning() or not playback or not background or not background.Parent then
				return
			end

			if not playback.Ready then
				stepWarmup()
				return
			end

			local frame = math.floor((os.clock() - playback.StartTime) * VideoConfig.FPS)
				% VideoConfig.TotalFrames

			if frame == playback.LastFrame then
				return
			end

			local framesPerSheet = VideoConfig.Columns * VideoConfig.Rows
			local sheetIndex = math.floor(frame / framesPerSheet) + 1
			local offset = frameOffset(frame % framesPerSheet)

			if sheetIndex ~= playback.CurrentSheet then
				if not swapSheet(sheetIndex, offset) then
					return
				end
			else
				playback.Current.ImageRectOffset = offset
			end

			playback.LastFrame = frame
		end

		local function initPlayback()
			playback = {
				Current = layerA,
				Next = layerB,
				CurrentSheet = 1,
				Ready = false,
				Warmup = 0,
				StartClock = os.clock(),
				StartTime = 0,
				Elapsed = 0,
				LastFrame = -1
			}

			playback.Current.Image = assets[1]
			playback.Current.ImageRectOffset = Vector2.zero
			playback.Current.ImageTransparency = VideoConfig.HiddenTransparency

			playback.Next.Image = assets[2] or assets[1]
			playback.Next.ImageRectOffset = Vector2.zero
			playback.Next.ImageTransparency = VideoConfig.HiddenTransparency
		end

		local function stopPlayback()
			if playback and playback.Ready then
				playback.Elapsed = os.clock() - playback.StartTime
			end

			playbackMaid:Clean()
			playbackConnection = nil
		end

		local function setPlayback(enabled)
			if not background or not background.Parent then
				return
			end

			if not VideoState.Enabled then
				enabled = false
			end

			if not enabled then
				if playbackConnection then
					stopPlayback()
				end

				background.Visible = false
				return
			end

			background.Visible = true

			if playbackConnection then
				return
			end

			if not playback then
				initPlayback()
			elseif playback.Ready then
				playback.StartTime = os.clock() - playback.Elapsed
			end

			playbackConnection = playbackMaid:Connect(RunService.RenderStepped, updateFrame)
		end

		local function isNodeHidden(node)
			return (node:IsA("GuiObject") and not node.Visible)
				or (node:IsA("ScreenGui") and not node.Enabled)
		end

		local function isWindowVisible()
			if not mainFrame or not mainFrame.Parent then
				return false
			end

			local ok, closed = pcall(function()
				return window.Closed == true
			end)

			if ok and closed then
				return false
			end

			local node = mainFrame

			while node and node ~= game do
				if isNodeHidden(node) then
					return false
				end

				node = node.Parent
			end

			local size = mainFrame.AbsoluteSize
			return size.X >= 50 and size.Y >= 50
		end

		local function loadAllSheets()
			local nextIndex, active, failed = 1, 0, false

			local function worker()
				while isRunning() do
					local index = nextIndex

					if index > VideoConfig.SheetCount then
						break
					end

					nextIndex = index + 1

					local ok, asset = pcall(loadSheet, index)
					assets[index] = ok and asset or nil

					if not assets[index] then
						failed = true
						logWarning(("Video sheet %d failed to load."):format(index))
					end
				end

				active -= 1
			end

			for _ = 1, math.min(SHEET_WORKERS, VideoConfig.SheetCount) do
				active += 1
				task.spawn(worker)
			end

			while active > 0 do
				task.wait(0.05)
			end

			return isRunning() and not failed
		end

		local function buildBackground()
			background = Instance.new("Frame")
			background.Name = "ZenraVideoBackground"
			background.Size = UDim2.fromScale(1, 1)
			background.Position = UDim2.fromScale(0, 0)
			background.BackgroundTransparency = 1
			background.BorderSizePixel = 0
			background.ZIndex = 0
			background.Parent = mainFrame

			layerA = createLayer("VideoLayerA")
			layerB = createLayer("VideoLayerB")

			task.spawn(pcall, function()
				ContentProvider:PreloadAsync({assets[1], assets[2]})
			end)
		end

		local function hookWindowEvents()
			if type(window.OnOpen) == "function" then
				pcall(window.OnOpen, window, function()
					setPlayback(true)
				end)
			end

			if type(window.OnClose) == "function" then
				pcall(window.OnClose, window, function()
					setPlayback(false)
				end)
			end

			if type(WindUI.ToggleAcrylic) == "function" then
				pcall(WindUI.ToggleAcrylic, WindUI, false)
			end
		end

		local function watchVisibility()
			local previous

			while isRunning() and background and background.Parent do
				if VideoState.Enabled then
					local visible = isWindowVisible()

					if visible ~= previous then
						previous = visible
						setPlayback(visible)
					end
				else
					previous = nil
				end

				task.wait(VISIBILITY_POLL)
			end
		end

		task.spawn(function()
			mainFrame = findMainFrame()

			if not mainFrame then
				if Runtime.Active then
					logWarning("Video background: WindUI main frame not found.")
				end

				return
			end

			local complete = loadAllSheets()

			if not complete or not isRunning() or not mainFrame.Parent then
				return
			end

			buildBackground()
			hookWindowEvents()

			VideoState.Apply = function()
				setPlayback(isWindowVisible())
			end

			setPlayback(isWindowVisible())
			task.spawn(watchVisibility)
		end)
	end

	createVideoBackground()

	G.VideoState = VideoState
end
