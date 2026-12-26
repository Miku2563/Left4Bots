// 重复加载脚本时，先释放旧实例控制的 Bot
if ("L4B2AttackPriority" in getroottable()
    && "ReleaseAll" in ::L4B2AttackPriority)
{
    ::L4B2AttackPriority.ReleaseAll()
}

::L4B2AttackPriority <-
{
    Enabled = true,
    Debug = true,
    ThinkInterval = 0.1,
    AttackInterval = 0.25,
    MaxDistance = 1500.0,
    LoseSightGrace = 0.6,    // 丢失视线后继续锁定当前目标的时间（秒）

    Priority =
    {
        [1] = 400,   // Smoker
        [5] = 300,   // Jockey
        [6] = 200,   // Charger
        [8] = 100    // Tank
    }

    // 实体索引 -> { Bot, Target, TargetClass, NextAttack, LastSeen }
    Controlled = {}

    function CanSee(bot, target)
    {
        local trace =
        {
            start = bot.EyePosition()
            end = target.EyePosition()
            ignore = bot
            mask = 0x4600400B
        }
        TraceLine(trace)

        if ("enthit" in trace && trace.enthit == target)
            return true
        if ("fraction" in trace && trace.fraction >= 0.99)
            return true
        return false
    }

    // 是否为存活的生还者 Bot
    function IsSurvivorBot(bot)
    {
        if (bot == null || !bot.IsValid())
            return false
        if (bot.IsDead())
            return false
        if (!IsPlayerABot(bot))
            return false
        return NetProps.GetPropInt(bot, "m_iTeamNum") == 2
    }

    function CanAttack(bot)
    {
        if (!IsSurvivorBot(bot))
            return false
        if (bot.IsIncapacitated() || bot.IsHangingFromLedge())
            return false

        local busyProps =
        [
            "m_reviveTarget",
            "m_tongueOwner",
            "m_jockeyAttacker",
            "m_pounceAttacker",
            "m_pummelAttacker",
            "m_carryAttacker"
        ]
        foreach (prop in busyProps)
        {
            if (NetProps.GetPropEntity(bot, prop) != null)
                return false
        }
        return true
    }

    function GetBestTarget(bot, infected)
    {
        local bestTarget = null
        local bestPriority = -1
        local bestDistance = MaxDistance

        foreach (target in infected)
        {
            if (target == null || !target.IsValid() || target.IsDead())
                continue

            local zclass = target.GetZombieType()
            if (!(zclass in Priority))
                continue

            local priority = Priority[zclass]
            if (priority < bestPriority)
                continue

            local distance = (bot.GetOrigin() - target.GetOrigin()).Length()
            if (distance > MaxDistance)
                continue
            if (priority == bestPriority && distance >= bestDistance)
                continue
            if (!CanSee(bot, target))
                continue

            bestTarget = target
            bestPriority = priority
            bestDistance = distance
        }
        return bestTarget
    }

    // 返回该 Bot 自己的记录；索引被复用时丢弃旧记录
    function GetData(bot)
    {
        local index = bot.GetEntityIndex()
        if (!(index in Controlled))
            return null

        if (Controlled[index].Bot != bot)
        {
            delete Controlled[index]
            return null
        }
        return Controlled[index]
    }

    // 当前锁定的目标是否仍可保留
    function CanKeepTarget(bot, data)
    {
        local target = data.Target
        if (target == null || !target.IsValid() || target.IsDead())
            return false
        if (NetProps.GetPropInt(target, "m_iTeamNum") != 3)
            return false
        if (NetProps.GetPropInt(target, "m_isGhost") != 0)
            return false
        // 同一玩家实体复活后可能换了特感类型
        if (target.GetZombieType() != data.TargetClass)
            return false
        if ((bot.GetOrigin() - target.GetOrigin()).Length() > MaxDistance)
            return false

        if (CanSee(bot, target))
        {
            data.LastSeen = Time()
            return true
        }
        return Time() - data.LastSeen <= LoseSightGrace
    }

    // 已锁定目标时，只有出现更高优先级的可见目标才切换
    function SelectTarget(bot, infected)
    {
        local best = GetBestTarget(bot, infected)
        local data = GetData(bot)

        if (data == null || !CanKeepTarget(bot, data))
            return best

        if (best != null
            && Priority[best.GetZombieType()] > Priority[data.TargetClass])
        {
            return best
        }
        return data.Target
    }

    function ForceAttack(bot, target)
    {
        local data = GetData(bot)
        local now = Time()
        local changed = (data == null || data.Target != target)

        if (!changed)
        {
            if (now < data.NextAttack)
                return
            // 宽限期内看不见目标时，不重复下令
            if (!CanSee(bot, target))
                return
        }

        CommandABot({ cmd = 0, bot = bot, target = target })

        Controlled[bot.GetEntityIndex()] <-
        {
            Bot = bot
            Target = target
            TargetClass = target.GetZombieType()
            NextAttack = now + AttackInterval
            LastSeen = now
        }

        if (Debug && changed)
        {
            printl("[L4B2 Attack Priority] " + bot.GetPlayerName()
                + " -> ZombieClass " + target.GetZombieType())
        }
    }

    function Release(bot)
    {
        if (GetData(bot) == null)
            return

        CommandABot({ cmd = 3, bot = bot })
        delete Controlled[bot.GetEntityIndex()]
    }

    // 清理死亡、离开、被玩家接管或换队的 Bot 记录
    function CleanupControlled()
    {
        local stale = []
        foreach (index, data in Controlled)
        {
            if (!IsSurvivorBot(data.Bot)
                || data.Bot.GetEntityIndex() != index)
            {
                stale.append(index)
            }
        }

        foreach (index in stale)
        {
            local bot = Controlled[index].Bot
            // 实体仍是 Bot 时，撤销残留命令
            if (bot != null && bot.IsValid() && IsPlayerABot(bot))
                CommandABot({ cmd = 3, bot = bot })
            delete Controlled[index]
        }
    }

    function ReleaseAll()
    {
        foreach (index, data in Controlled)
        {
            local bot = data.Bot
            if (bot != null && bot.IsValid() && IsPlayerABot(bot))
                CommandABot({ cmd = 3, bot = bot })
        }
        Controlled.clear()
    }

    function Update()
    {
        CleanupControlled()

        local bots = []
        local infected = []
        local classes = {}
        local player = null

        while ((player = Entities.FindByClassname(player, "player")) != null)
        {
            if (!player.IsValid() || player.IsDead())
                continue

            local team = NetProps.GetPropInt(player, "m_iTeamNum")
            if (team == 2)
            {
                if (IsPlayerABot(player))
                    bots.append(player)
                continue
            }
            if (team != 3)
                continue
            if (NetProps.GetPropInt(player, "m_isGhost") != 0)
                continue

            local zclass = player.GetZombieType()
            if (!(zclass in Priority))
                continue

            classes[zclass] <- true
            infected.append(player)
        }

        local needOverride = classes.len() >= 2

        foreach (bot in bots)
        {
            if (!Enabled || !needOverride || !CanAttack(bot))
            {
                Release(bot)
                continue
            }

            local target = SelectTarget(bot, infected)
            if (target == null || target.GetZombieType() == 8)
            {
                Release(bot)
                continue
            }
            ForceAttack(bot, target)
        }
        return ThinkInterval
    }
}

local thinker = Entities.FindByName(null, "l4b2_attack_priority_thinker")
if (thinker == null)
{
    thinker = SpawnEntityFromTable("logic_script",
    {
        targetname = "l4b2_attack_priority_thinker"
    })
}
if (thinker != null)
{
    thinker.ValidateScriptScope()
    local scope = thinker.GetScriptScope()
    scope.AttackPriorityThink <- function()
    {
        return ::L4B2AttackPriority.Update()
    }
    AddThinkToEnt(thinker, "AttackPriorityThink")
}
printl("[L4B2 Attack Priority] Loaded")
