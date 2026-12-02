--!strict
-- A minimal fake of the Roblox API platform/render uses (tests only, not a Roblox emulation): Vector3 / Vector2 /
-- Color3 / CFrame values, Instances with Parent / children / attributes, workspace.CurrentCamera, an EditableMesh
-- that records what is written, AssetService:CreateEditableMesh / CreateMeshPartAsync, Content.fromObject, Enum.
-- R.counts: meshes, meshparts, batchset (calls of BatchSetValues), destroyed.
local fake = {}

function fake.new(): any
	local R: any = {}
	local counts = { meshes = 0, meshparts = 0, batchset = 0, destroyed = 0 }
	R.counts = counts

	local V3 = {}
	local V3mt: any = {}
	local function v3(x: number, y: number, z: number): any
		return setmetatable({ X = x, Y = y, Z = z }, V3mt)
	end
	V3mt.__index = function(v: any, k: string): any
		if k == "Unit" then
			local l = math.sqrt(v.X * v.X + v.Y * v.Y + v.Z * v.Z)
			return if l > 0 then v3(v.X / l, v.Y / l, v.Z / l) else v3(0, 0, 0)
		elseif k == "Magnitude" then
			return math.sqrt(v.X * v.X + v.Y * v.Y + v.Z * v.Z)
		end
		return nil
	end
	V3mt.__add = function(a: any, b: any): any
		return v3(a.X + b.X, a.Y + b.Y, a.Z + b.Z)
	end
	function V3.new(x: number?, y: number?, z: number?): any
		return v3(x or 0, y or 0, z or 0)
	end
	R.Vector3 = V3
	R.Vector2 = {
		new = function(x: number?, y: number?): any
			return { X = x or 0, Y = y or 0 }
		end,
	}
	R.Color3 = {
		new = function(r: number?, g: number?, b: number?): any
			return { R = r or 0, G = g or 0, B = b or 0 }
		end,
		fromHSV = function(h: number, s: number, v: number): any
			return { R = v, G = v * (1 - s), B = h }
		end,
	}

	-- CFrame: position + rotation columns X, Y, Z
	local CFmt: any = {}
	local function cf(p: any, X: any, Y: any, Z: any): any
		return setmetatable({ Position = p, XVector = X, YVector = Y, ZVector = Z }, CFmt)
	end
	local function rot(c: any, v: any): any
		return v3(
			c.XVector.X * v.X + c.YVector.X * v.Y + c.ZVector.X * v.Z,
			c.XVector.Y * v.X + c.YVector.Y * v.Y + c.ZVector.Y * v.Z,
			c.XVector.Z * v.X + c.YVector.Z * v.Y + c.ZVector.Z * v.Z
		)
	end
	CFmt.__mul = function(a: any, b: any): any
		return cf(a.Position + rot(a, b.Position), rot(a, b.XVector), rot(a, b.YVector), rot(a, b.ZVector))
	end
	R.CFrame = {
		new = function(x: number?, y: number?, z: number?): any
			return cf(v3(x or 0, y or 0, z or 0), v3(1, 0, 0), v3(0, 1, 0), v3(0, 0, 1))
		end,
		fromMatrix = function(p: any, X: any, Y: any, Z: any?): any
			local z = Z
			if not z then
				z = v3(X.Y * Y.Z - X.Z * Y.Y, X.Z * Y.X - X.X * Y.Z, X.X * Y.Y - X.Y * Y.X)
			end
			return cf(p, X, Y, z)
		end,
	}

	-- Instances
	local function newInstance(class: string): any
		local props: any = { ClassName = class, Name = class }
		local children: { any } = {}
		local attrs: { [string]: any } = {}
		local inst: any = {}
		local parent: any = nil
		function inst.SetAttribute(_self: any, k: string, v: any)
			attrs[k] = v
		end
		function inst.GetAttribute(_self: any, k: string): any
			return attrs[k]
		end
		function inst.FindFirstChild(_self: any, n: string): any
			for _, c in children do
				if c.Name == n then
					return c
				end
			end
			return nil
		end
		function inst.GetChildren(_self: any): { any }
			return table.clone(children)
		end
		function inst.Destroy(self: any)
			counts.destroyed += 1
			self.Parent = nil
		end
		inst._children = children
		return setmetatable(inst, {
			__index = function(_t: any, k: string): any
				if k == "Parent" then
					return parent
				end
				local p = props[k]
				if p ~= nil then
					return p
				end
				for _, c in children do
					if c.Name == k then
						return c
					end
				end
				return nil
			end,
			__newindex = function(self: any, k: string, v: any)
				if k == "Parent" then
					if parent then
						local i = table.find(parent._children, self)
						if i then
							table.remove(parent._children, i)
						end
					end
					parent = v
					if v then
						table.insert(v._children, self)
					end
				else
					props[k] = v
				end
			end,
		})
	end
	R.Instance = { new = newInstance }
	R.workspace = newInstance("Workspace")
	R.workspace.CurrentCamera = newInstance("Camera")

	-- EditableMesh
	local function newMesh(): any
		counts.meshes += 1
		-- (Studio, 2026-12-01: vertices without AddColor have white default colours; the texture is multiplied by
		-- the vertex colour; the counter-clockwise side of a triangle is drawn)
		local m: any = { positions = {}, nv = 0, nf = 0, colors = {}, tris = {} }
		function m.AddVertex(self: any, p: any): number
			self.nv += 1
			self.positions[self.nv] = p
			return self.nv
		end
		function m.AddUV(_self: any, _uv: any): number
			return 1
		end
		function m.AddNormal(_self: any, _n: any): number
			return 1
		end
		function m.AddColor(self: any, c: any, _a: number): number
			table.insert(self.colors, c)
			return #self.colors
		end
		function m.SetColor(self: any, id: number, c: any)
			self.colors[id] = c
		end
		function m.AddTriangle(self: any, a: number, b: number, c: number): number
			assert(a >= 1 and a <= self.nv and b >= 1 and b <= self.nv and c >= 1 and c <= self.nv, "bad vertex id")
			self.nf += 1
			table.insert(self.tris, { a, b, c })
			return self.nf
		end
		function m.SetFaceUVs(_self: any, _f: number, _ids: any) end
		function m.SetFaceNormals(_self: any, _f: number, _ids: any) end
		function m.SetFaceColors(_self: any, _f: number, _ids: any) end
		function m.BatchSetValues(self: any, ids: { number }, values: { any })
			assert(#ids == #values, "BatchSetValues: length mismatch")
			counts.batchset += 1
			for i, id in ids do
				self.positions[id] = values[i]
			end
		end
		function m.Destroy(_self: any) end
		return m
	end
	R.AssetService = {
		CreateEditableMesh = function(_self: any): any
			return newMesh()
		end,
		CreateMeshPartAsync = function(_self: any, content: any): any
			counts.meshparts += 1
			local p = newInstance("MeshPart")
			p.MeshContent = content
			p.Transparency = 0
			p.DoubleSided = false
			return p
		end,
	}
	R.Content = {
		fromObject = function(o: any): any
			return { object = o }
		end,
	}
	R.Enum = {
		Material = { SmoothPlastic = "SmoothPlastic" },
		CameraType = { Scriptable = "Scriptable" },
		NormalId = { Back = "Back" },
		RenderFidelity = { Precise = "Precise" },
		CollisionFidelity = { Box = "Box" },
	}
	return R
end

return fake
