    -- BEGIN BOOX PEN BINDINGS
    -- Generated from scripts/boox_android_bindings.lua: edit it there.
    -- scripts/inject_bindings.ps1 replaces everything between the markers.
    -- Calls the pen methods of MainActivity.kt. All of them return without
    -- waiting for the pen; the work is done on the Android UI thread.
    do
        -- A missing method or a Java exception must cost a log line, not the
        -- app: JNI aborts on a NULL method id, and an exception that is still
        -- pending when JNI:context detaches the thread ends the process.
        local function booxFailed(jni, method)
            if jni.env[0].ExceptionCheck(jni.env) == 0 then return false end
            jni.env[0].ExceptionDescribe(jni.env)
            jni.env[0].ExceptionClear(jni.env)
            android.LOGE("boox pen: exception in " .. method)
            return true
        end

        -- result: "void", "bool" (false on failure) or "string" ("" on failure)
        -- str: optional Lua string, passed as the last argument
        local function booxCall(result, method, signature, str, ...)
            local args, n = { ... }, select("#", ...)
            return JNI:context(android.app.activity.vm, function(jni)
                local env, activity = jni.env, android.app.activity.clazz
                local value -- what to return on failure
                if result == "bool" then value = false elseif result == "string" then value = "" end
                local clazz = env[0].GetObjectClass(env, activity)
                local id = env[0].GetMethodID(env, clazz, method, signature)
                env[0].DeleteLocalRef(env, clazz)
                if booxFailed(jni, method) or id == nil then return value end

                local jstr
                if str then
                    jstr = env[0].NewStringUTF(env, str)
                    if booxFailed(jni, method) or jstr == nil then return value end
                    n = n + 1
                    args[n] = jstr
                end
                if result == "bool" then
                    local res = env[0].CallBooleanMethod(env, activity, id, unpack(args, 1, n))
                    if not booxFailed(jni, method) then value = res == 1 end
                elseif result == "string" then
                    local res = env[0].CallObjectMethod(env, activity, id, unpack(args, 1, n))
                    if not booxFailed(jni, method) and res ~= nil then
                        value = jni:to_string(res)
                        env[0].DeleteLocalRef(env, res)
                    end
                else
                    env[0].CallVoidMethod(env, activity, id, unpack(args, 1, n))
                    booxFailed(jni, method)
                end
                if jstr then env[0].DeleteLocalRef(env, jstr) end
                return value
            end)
        end

        --- True on Onyx Boox devices.
        android.booxIsSupported = function()
            return booxCall("bool", "booxIsSupported", "()Z")
        end

        --- True while the pen touches the screen and shortly after it lifts.
        android.booxIsPenDown = function()
            return booxCall("bool", "booxIsPenDown", "()Z")
        end

        --- True only while the pen touches the screen.
        android.booxIsStrokeActive = function()
            return booxCall("bool", "booxIsStrokeActive", "()Z")
        end

        --- Switches live inking on or off.
        -- Switching off ends a stroke in progress: poll once more afterwards.
        -- @param excludeRectsJson JSON array of {x, y, w, h}, areas without ink
        android.booxSetDrawingMode = function(enabled, excludeRectsJson)
            booxCall("void", "booxSetDrawingMode", "(ZLjava/lang/String;)V",
                excludeRectsJson or "[]", ffi.new("int32_t", enabled and 1 or 0))
        end

        --- Replaces the areas without ink of the running session.
        -- Call it after every rotation as well.
        android.booxSetExcludeRects = function(excludeRectsJson)
            booxCall("void", "booxSetExcludeRects", "(Ljava/lang/String;)V", excludeRectsJson or "[]")
        end

        android.booxSetPenWidth = function(width)
            -- C varargs carry a float as a double
            booxCall("void", "booxSetPenWidth", "(F)V", nil, ffi.new("double", width))
        end

        --- @param color KOReader gray, 0 (black) to 255 (white)
        android.booxSetPenColor = function(color)
            booxCall("void", "booxSetPenColor", "(I)V", nil, ffi.new("int32_t", color))
        end

        --- @param style 0 pencil, 1 brush (fountain pen), 2 marker, 3 ballpoint
        android.booxSetPenStyle = function(style)
            booxCall("void", "booxSetPenStyle", "(I)V", nil, ffi.new("int32_t", style))
        end

        --- Finished strokes since the last call, as a Lua table literal, or "".
        android.booxPollStrokes = function()
            return booxCall("string", "booxPollStrokes", "()Ljava/lang/String;")
        end

        android.booxClearStrokes = function()
            booxCall("void", "booxClearStrokes", "()V")
        end
    end
    -- END BOOX PEN BINDINGS
