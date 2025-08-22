extends Node
var screen_tex: ImageTexture=ImageTexture.new()
var rd : RenderingDevice
var fb : RID
var screen : CanvasItem
var colors := PackedByteArray()
const VERSION_STRING="0.0"
var t = 0.0
const work_group_size:=Vector3i(24,24,1)
const SIZE_OF_BLOCK=24*4
var pipelines=[]
var out_textures=[]
var screen_textures_in: Array = []
var screen_textures_out: Array = []
var global_pass_index: int = 0
var num_frames: int=0
enum phase {
	VACUUM=0,
	SOLID=1,
	LIQUID=2,
	GAS=3
}
enum Flags{
	IS_PARTICULATE=1<<2,
	IS_PERMEABLE_BY_FLUID=1<<3,
	IS_PERMEABLE_BY_GAS=1<<4,
	IS_PERMEABLE_BY_SOLID=1<<5,
	IS_PERMEABLE_BY_PARTICLE=1<<6,
	IS_STATIC=1<<7
}

class PushConstantStruct:
	var chunkSize: Vector2i
	var bufferOffset: Vector2i
	var num_iters: int
	var iterationIndex: int
	var deltaX: float
	var deltaY: float
	var timeDeltaTime: Vector2
	var gravity: Vector2
	func _init(pixels_per_meter:Vector2, chunk_size: Vector2i, buffer_offset: Vector2i):
		self.num_iters = 0
		self.gravity = Vector2(0.0, -1000.0) # Default gravity vector
		self.iterationIndex = 0
		self.deltaX = 1.0 / pixels_per_meter.x
		self.deltaY = 1.0 / pixels_per_meter.y
		timeDeltaTime = Vector2(0.0, 0.0)
		self.chunkSize = chunk_size
		self.bufferOffset = buffer_offset
		
	func _frame(delta: float)->PushConstantStruct:
		self.timeDeltaTime.x += delta
		self.timeDeltaTime.y = delta
		return self
	func _iter(iteration: int, _num_iters: int):
		self.iterationIndex = iteration
		self.num_iters = _num_iters
		return self
	func _pack() -> PackedByteArray:
		var packed: PackedByteArray = PackedByteArray()
		packed.resize(48)
		packed.encode_s32(0, self.chunkSize.x)
		packed.encode_s32(4, self.chunkSize.y)
		packed.encode_s32(8, self.bufferOffset.x)
		packed.encode_s32(12, self.bufferOffset.y)
		packed.encode_float(16, self.timeDeltaTime.x)
		packed.encode_float(20, self.timeDeltaTime.y)
		packed.encode_s32(24, self.num_iters)
		packed.encode_s32(28, self.iterationIndex)
		packed.encode_float(32, self.gravity.x)
		packed.encode_float(36, self.gravity.y)
		packed.encode_float(40, self.deltaX)
		packed.encode_float(44, self.deltaY)
		return packed
	func _repack(packed: PackedByteArray, i: int) -> PackedByteArray:
		packed.encode_s32(28,i)
		return packed
class ComputeShaderStage:
	var shader: RID
	var uniformSets: Array
	func _init():
		self.shader = RID()
		self.uniformSets= []
	func _load_from_file (rd: RenderingDevice, file_path: String):
		var shader_spirv: RDShaderSPIRV = load(file_path).get_spirv()
		self.shader = rd.shader_create_from_spirv(shader_spirv)
		return self
	func _run_compute_shader_stage(rd: RenderingDevice,
		compute_list: int,
		work_group_size: Vector3i,
		push: PushConstantStruct,
		uniform_set_index: int,
		delta: float = 0.0,
		num_iters: int = 1,
		barrier_every_iteration: bool = true,
		barrier_at_end: bool = true,
		randomize_index: bool = false)->int:
		# Bind the uniform sets if any
		var uniform_set=self.uniformSets[0]
		rd.compute_list_bind_uniform_set(compute_list, uniform_set, 0)
		#set the push constants
		for i in range(num_iters):
			var index=i;
			if randomize_index:
				index=randi();
			var pushBuf=push._iter(index,num_iters)._pack()
			# Repack the push constant for each iteration		
			rd.compute_list_set_push_constant(compute_list, pushBuf, pushBuf.size())
			# Dispatch the compute shader with the specified size
			var x=push.chunkSize.x;
			var y=push.chunkSize.y;
			x=int(ceil(x/work_group_size.x));
			y=int(ceil(work_group_size.y));
			rd.compute_list_dispatch(compute_list, x,y,1)
			if barrier_every_iteration:
				# Add a barrier after each iteration if specified
				rd.compute_list_add_barrier(compute_list)
				#rd.barrier(rd.BARRIER_MASK_TRANSFER)
			uniform_set_index+=1
		if barrier_at_end && !barrier_every_iteration:
			# Add a barrier at the end of the compute list if specified	
			rd.compute_list_add_barrier(compute_list)
		# End the compute list
		rd.compute_list_end()
		return uniform_set_index
	func _bind_textures(rd: RenderingDevice, textures_in: Array, textures_out: Array, uniformSetBinding: int = 0)->ComputeShaderStage:
		var uniforms = []
		var textures = textures_in + textures_out
		for i in range(len(textures)):
			var texture_rid: RID = textures[i]
			if texture_rid== RID():
				continue
			var uniformBinding: int = i
			var uniform: RDUniform = RDUniform.new()
			uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
			uniform.binding = uniformBinding
			uniform.add_id(texture_rid)
			# Add the uniform to the uniform set
			uniforms.append(uniform)
		# Create a uniform set for the textures
		var uniform_set = rd.uniform_set_create(uniforms,self.shader,uniformSetBinding)
		self.uniformSets.append(uniform_set)
		return self

	
class GPUMaterialType:
	var ID: int
	var Type: int
	var Flags: int
	var RGB: int
	var livingOrganismID: int
	var rigidBodyID: int
	var particleID: int
	var entityID: int

class GPUMaterialProperties:
	var density: float
	var temp: float
	var attributes: Array

class GPUMaterialUpdate:
	var lastUpdateTime: float
	var lifeTime: float
	var counter1: float
	var counter2: float
	
class GPUMaterial:
	var type: GPUMaterialType
	var properties: GPUMaterialProperties
	var updateState: GPUMaterialUpdate
	func _init():
		type = GPUMaterialType.new()
		properties = GPUMaterialProperties.new()
		updateState = GPUMaterialUpdate.new()
	static func encode_vector4f(buf: PackedByteArray, vec: Vector4, offset: int):
		buf.encode_float(offset, vec.x)
		buf.encode_float(offset + 4, vec.y)
		buf.encode_float(offset + 8, vec.z)
		buf.encode_float(offset + 12, vec.w)
	static func encode_vector4h(buf: PackedByteArray, vec: Vector4, offset: int):
		buf.encode_half(offset, vec.x)
		buf.encode_half(offset + 2, vec.y)
		buf.encode_half(offset + 4, vec.z)
		buf.encode_half(offset + 6, vec.w)
	static func encode_vector4i(buf: PackedByteArray, vec: Vector4i, offset: int):
		buf.encode_s32(offset, vec.x)
		buf.encode_s32(offset + 4, vec.y)
		buf.encode_s32(offset + 8, vec.z)
		buf.encode_s32(offset + 12, vec.w)
	static func decode_vector4f(buf: PackedByteArray, offset: int) -> Vector4:
		return Vector4(
			buf.decode_float(offset),
			buf.decode_float(offset + 4),
			buf.decode_float(offset + 8),
			buf.decode_float(offset + 12)
		)
	static func decode_vector4h(buf: PackedByteArray, offset: int) -> Vector4:
		return Vector4(
			buf.decode_half(offset),
			buf.decode_half(offset + 2),
			buf.decode_half(offset + 4),
			buf.decode_half(offset + 6)
		)
	static func decode_vector4i(buf: PackedByteArray, offset: int) -> Vector4i:
		return Vector4i(
			buf.decode_s32(offset),
			buf.decode_s32(offset + 4),
			buf.decode_s32(offset + 8),
			buf.decode_s32(offset + 12)
		)
	func _pack( buf: PackedByteArray, size: Vector2i, x: int, y_: int) -> PackedByteArray:
		var y=y_;
		var type_data := Vector4i(
			self.type.ID,
			self.type.Type,
			self.type.Flags,
			self.type.RGB
		)
		var IDS := Vector4i(
			self.type.livingOrganismID,
			self.type.rigidBodyID,
			self.type.particleID,
			self.type.entityID
		)
		while len(self.properties.attributes) < 14:
			self.properties.attributes.append(0.0) # Ensure we have enough attributes

		var properties_data1 := Vector4(
			self.properties.density,
			self.properties.temp,
			self.properties.attributes[0],
			self.properties.attributes[1]
		)
		var properties_data2 := Vector4(
			self.properties.attributes[2],
			self.properties.attributes[3],
			self.properties.attributes[4],
			self.properties.attributes[5]
		)
		var properties_data3 := Vector4(
			self.properties.attributes[6],
			self.properties.attributes[7],
			self.properties.attributes[8],
			self.properties.attributes[9]
		)
		var properties_data4 := Vector4(
			self.properties.attributes[10],
			self.properties.attributes[11],
			self.properties.attributes[12],
			self.properties.attributes[13]
		)
		var update_data := Vector4(
			self.updateState.lastUpdateTime,
			self.updateState.lifeTime,
			self.updateState.counter1,
			self.updateState.counter2
		)
		var offset=(size.x*y+x)*4*4;
		var offset2=(size.x*y+x)*2*4;
		var ix=0
		encode_vector4i(buf,type_data, ix+offset)
		ix+=size.x*size.y*16;
		encode_vector4i(buf,IDS, ix+offset)
		ix+=size.x*size.y*16;
		encode_vector4h(buf, properties_data1, ix+offset2)
		ix+=size.x*size.y*8;
		encode_vector4f(buf, properties_data2, ix+offset)
		ix+=size.x*size.y*16;
		encode_vector4h(buf, properties_data3, ix+offset2)
		ix+=size.x*size.y*8;
		encode_vector4h(buf, properties_data4, ix+offset2)
		ix+=size.x*size.y*8;
		encode_vector4f(buf, update_data, ix+offset)
		return buf
	func _unpack(buf: PackedByteArray, size: Vector2i, x: int = 0, y_: int=0) -> GPUMaterial:
		var ix=0
		var y =y_;
		var offset=(x*size.y+y)*16
		var type_data = decode_vector4i(buf, offset+ix)
		self.type.ID = type_data.x
		self.type.Type = type_data.y
		self.type.Flags = type_data.z
		self.type.RGB = type_data.w
		ix+=size.x*size.y*16;
		var IDS = decode_vector4i(buf, offset+ix)
		self.type.livingOrganismID = IDS.x
		self.type.rigidBodyID = IDS.y
		self.type.particleID = IDS.z
		self.type.entityID = IDS.w
		ix+=size.x*size.y*16;
		var properties_data1 = decode_vector4h(buf, offset/2+ix)
		self.properties.density = properties_data1.x
		self.properties.temp = properties_data1.Y
		self.properties.attributes=[
		]
		self.properties.attributes.append(properties_data1.z)
		self.properties.attributes.append(properties_data1.w)
		ix+=size.x*size.y*8;
		var properties_data2 = decode_vector4f(buf, offset+ix)
		self.properties.attributes.append(properties_data2.x)
		self.properties.attributes.append(properties_data2.y)
		self.properties.attributes.append(properties_data2.z)
		self.properties.attributes.append(properties_data2.w)
		offset+=size.x*size.y*16;
		var properties_data3 = decode_vector4h(buf, offset/2+ix)
		self.properties.attributes.append(properties_data3.x)
		self.properties.attributes.append(properties_data3.y)
		self.properties.attributes.append(properties_data3.z)
		self.properties.attributes.append(properties_data3.w)
		offset+=size.x*size.y*8;
		var properties_data4 = decode_vector4h(buf, offset/2+ix)
		self.properties.attributes.append(properties_data4.x)
		self.properties.attributes.append(properties_data4.y)
		self.properties.attributes.append(properties_data4.z)
		self.properties.attributes.append(properties_data4.w)
		offset+=size.x*size.y*8;
		var update_data = decode_vector4f(buf, offset+ix)
		self.updateState.lastUpdateTime = update_data.x
		self.updateState.lifeTime = update_data.y
		self.updateState.counter1 = update_data.z
		self.updateState.counter2 = update_data.w
		return self

var AIR: GPUMaterial
var WATER: GPUMaterial
var STONE: GPUMaterial
func SetupMaterials():
	STONE=GPUMaterial.new()
	STONE.type=GPUMaterialType.new()
	STONE.type.ID=3
	STONE.type.Flags = Flags.IS_STATIC
	STONE.type.Type=phase.SOLID
	STONE.type.RGB=0x3c4e30
	WATER=GPUMaterial.new()
	WATER.type=GPUMaterialType.new()
	WATER.type.ID=2
	WATER.type.Flags=Flags.IS_PERMEABLE_BY_PARTICLE | Flags.IS_PERMEABLE_BY_FLUID | Flags.IS_PERMEABLE_BY_SOLID
	WATER.type.Type=phase.LIQUID
	WATER.type.RGB=0x003e7f
	WATER.type.livingOrganismID=-1
	WATER.type.rigidBodyID=-1
	WATER.type.particleID=-1
	WATER.type.entityID=-1
	WATER.properties=GPUMaterialProperties.new()
	WATER.properties.density=1000.0
	WATER.properties.temp=300.0
	WATER.properties.attributes.append(0.0)#vel.x
	WATER.properties.attributes.append(-0.1)#vel.y
	WATER.properties.attributes.append(9000.0)#pressure
	WATER.properties.attributes.append(0.0)#tmp velocity x
	WATER.properties.attributes.append(-0.0)#tmp velocity y
	WATER.properties.attributes.append(1.002e-6)#kinematic viscosity
	WATER.updateState=GPUMaterialUpdate.new()
	WATER.updateState.lastUpdateTime=-1
	WATER.updateState.lifeTime=0
	WATER.updateState.counter1=0
	WATER.updateState.counter2=0
	AIR=GPUMaterial.new()
	AIR.type=GPUMaterialType.new()
	AIR.type.ID=1
	AIR.type.Type=phase.GAS
	AIR.type.Flags=Flags.IS_PERMEABLE_BY_GAS | Flags.IS_PERMEABLE_BY_FLUID | Flags.IS_PERMEABLE_BY_PARTICLE | Flags.IS_PERMEABLE_BY_SOLID
	AIR.type.RGB=0x0003c
	AIR.type.livingOrganismID=-1
	AIR.type.rigidBodyID=-1
	AIR.type.particleID=-1
	AIR.type.entityID=-1
	AIR.properties=GPUMaterialProperties.new()
	AIR.properties.density=1.6
	AIR.properties.temp=300.0
	AIR.properties.attributes.append(.0)#vel.x
	AIR.properties.attributes.append(-5.0)#vel.y
	AIR.properties.attributes.append(101325)#pressure
	AIR.properties.attributes.append(0.0)#tmp velocity x
	AIR.properties.attributes.append(0.0)#tmp velocity y
	AIR.properties.attributes.append(1.5e-5)#kinematic viscosity
	AIR.updateState=GPUMaterialUpdate.new()
	AIR.updateState.lastUpdateTime=-1
	AIR.updateState.lifeTime=0
	AIR.updateState.counter1=0
	AIR.updateState.counter2=0

var pixels_per_meter = Vector2(8.0, 8.0) # Pixels per meter
class ChunkGenerator:
	pass
class Chunk:
	var data: PackedByteArray
	var textures: Array
	var size: Vector2i
	var xy: Vector2i
	var _seed : int
	var entityIDs: Array
	var changedOnCpu: bool = false
	var maybeChangedOnGpu: bool = false
	var maybeChangedOnScreen: bool = false
	var timeLastChanged: int = 0
	var timeLastAccessed: int = 0
	static func createTextureForCompute(rd: RenderingDevice, width: int, height: int, format: int, data_: PackedByteArray, mode: int=2, shared: bool = false) -> RID:
		var fmt= RDTextureFormat.new()
		fmt.width=	width
		fmt.height= height
		fmt.format = format
		if mode==2:
			fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT |  RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		elif mode==1:
			fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT |  RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		elif mode==0:
			fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT |  RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT  | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
		var tex: RID
		tex = rd.texture_create(fmt,RDTextureView.new(),[data_])
		if shared:
			tex = rd.texture_create_shared(RDTextureView.new(),tex)
		return tex

	func _init(_size: Vector2i, _xy: Vector2i, _seed: int):
		self.size = _size
		self.xy = _xy
		self._seed = _seed
		self.data = PackedByteArray()
		self.data.resize(_size.x * _size.y * SIZE_OF_BLOCK)
	func _map(rd:RenderingDevice , _xy: Vector2i, _size: Vector2i, generator: ChunkGenerator) -> Chunk:
		var filename : String = "res://generated/chunks/chunk_" + str(xy.x) + "_" + str(xy.y) + ".chunk"
		self.xy=_xy
		self.size=_size
		if self.data.size()<=self.size.x*self.size.y*SIZE_OF_BLOCK:
			self.data.resize(self.size.x*self.size.y*SIZE_OF_BLOCK)
		if FileAccess.file_exists(filename):
			self._load_from_file(filename)
		else:
			generator._generate_chunk_data(size,xy,self.data,self._seed)
			self.changedOnCpu = true
			self.maybeChangedOnGpu = false
			self.timeLastAccessed = Time.get_ticks_usec()
			self.timeLastChanged = Time.get_ticks_usec()
			var _entityIDs=generator._populate_chunk_entities(size,xy,self.data,self._seed)
			self.entityIDs = _entityIDs
			self._save_to_file(filename)
		if rd!=null:
			self.maybeChangedOnGpu=false
			if self.textures.size()==0:
				self._create_gpu_storage(rd)
			self._write_to_gpu(rd)
		return self

	func _create_gpu_storage(rd: RenderingDevice) -> Chunk:
		self.textures = []
		var fmts = [RenderingDevice.DATA_FORMAT_R32G32B32A32_SINT,
			RenderingDevice.DATA_FORMAT_R32G32B32A32_SINT,
			RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT,
			RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT,
			RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT,
			RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT,
			RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT]
		var bytes=[4,4,2,4,2,2,4,0]
		var index=0
		var index2=self.size.x*self.size.y*4*4
		for i in range(len(fmts)):
			var texture: RID = self.createTextureForCompute(rd, self.size.x, self.size.y, fmts[i], self.data.slice(index,index2),2)
			if texture == RID():
				print_debug("Failed to create texture for chunk data.")
				break
			self.textures.append(texture)
			index=index2
			index2+=bytes[i+1]*self.size.x*self.size.y*4
		return self
	func _write_to_gpu(rd: RenderingDevice):
		print_debug("writing chunk to gpu with x=%d,y=%d"%[self.xy.x,self.xy.y])
		if self.maybeChangedOnGpu:
			return
		if self.maybeChangedOnScreen:
			return
		if len(self.textures) == 0:
			self._create_gpu_storage(rd)
		if self.data.size()==0:
			return
		var index=0
		var index2=self.size.x*self.size.y*16
		var bytes=[4,4,2,4,2,2,4,0]
		for i in range(7):
			rd.texture_update(self.textures[i], 0, self.data.slice(index,index2))
			index=index2
			index2+=self.size.x*self.size.y*bytes[i+1]*4
		self.maybeChangedOnGpu = true
	
	func _read_from_gpu(rd: RenderingDevice) -> Chunk:
		if len(self.textures)==0:
			return self
		var data_replace: PackedByteArray = PackedByteArray()
		var index=0
		var index2=16*self.size.x*self.size.y
		var i=0
		var bytes=[4,4,2,4,2,2,4,0]
		for texture2 in self.textures:
			if texture2 == RID():
				data_replace.append_array(self.data.slice(index,index2))
				print_debug("Texture not found in chunk, using existing data.")
			else:
				data_replace.append_array(rd.texture_get_data(texture2, 0))
			index=index2
			index2+=bytes[i+1]*self.size.x*self.size.y*4
			i+=1
		if data_replace.size() != self.data.size():
			print_debug("Data size mismatch in chunk read from GPU. Expected: ", self.data.size(), " but got: ", data_replace.size())
		self.data = data_replace
		self.maybeChangedOnGpu = false
		self.changedOnCpu = true
		self.timeLastAccessed = Time.get_ticks_usec()
		self.timeLastChanged = Time.get_ticks_usec()
		return self
	func _unmap(rd: RenderingDevice ) -> Chunk:
		var filename : String = "res://generated/chunks/chunk_" + str(xy.x) + "_" + str(xy.y) + ".chunk"
		if FileAccess.file_exists(filename):
			if self.changedOnCpu or self.maybeChangedOnGpu:
				if self.maybeChangedOnGpu && rd!= null:
					self._read_from_gpu(rd)
				self._save_to_file(filename)
		return self
	func _save_to_file(filename: String) -> Chunk:
		var file = FileAccess.open(filename, FileAccess.WRITE)
		file.store_string(VERSION_STRING+"\n")
		file.store_string(str(self.size.x)+"\n")
		file.store_string(str(self.size.y)+"\n")
		file.store_string(str(self.xy.x)+"\n")
		file.store_string(str(self.xy.y)+"\n")
		file.store_string(str(self._seed)+"\n")
		file.store_string(str(self.entityIDs.size())+"\n")
		for entityID in self.entityIDs:
			file.store_string(str(entityID.x)+"\n")
			file.store_string(str(entityID.y)+"\n")
			file.store_string(str(entityID.id)+"\n")
		file.store_string(str(self.data.size())+"\n")
		file.store_buffer(self.data);
		file.close()
		return self
	func _load_from_file(filename: String) -> Chunk:
		print_debug("loading chunk from file: %s"%filename)
		var file = FileAccess.open(filename, FileAccess.READ)
		if !file.get_line().begins_with(VERSION_STRING):
			print_debug("Invalid chunk file version")
		var size_x = file.get_line().to_int()
		var size_y = file.get_line().to_int()
		var xy_x = file.get_line().to_int()
		var xy_y = file.get_line().to_int()
		var _seed = file.get_line().to_int()
		self.size= Vector2i(size_x, size_y)
		self.xy = Vector2i(xy_x, xy_y)
		self._seed = _seed
		var entity_count = file.get_line().to_int()
		self.entityIDs = []
		for i in range(entity_count):
			var entity_x = file.get_line().to_float()
			var entity_y = file.get_line().to_float()
			var entity_id = file.get_line().to_int()
			self.entityIDs.append({"x": entity_x, "y": entity_y, "id": entity_id})
		var data_size = file.get_line().to_int()
		self.data=file.get_buffer(data_size)
		file.close()
		return self
	func _get_material_at(x_: int, y_: int) -> GPUMaterial:
		var x = x_ - self.xy.x
		var y = y_ - self.xy.y
		if self.data.size() == 0:
			print_debug("Chunk data is empty, cannot get material at position: ", x_, y_)
			return null
		if x < 0 or x >= self.size.x or y < 0 or y >= self.size.y:
			return null
		return GPUMaterial.new()._unpack(self.data, self.size, x,y)
	func _set_material_at(x_: int, y_: int, material: GPUMaterial) -> void:
		var x = x_- self.xy.x
		var y = y_- self.xy.y
		if x < 0 or x >= self.size.x or y < 0 or y >= self.size.y:
			return
		var index = (y * self.size.x + x)
		material._pack(self.data, self.size, x,y)
		self.changedOnCpu = true
		self.maybeChangedOnGpu = false
		self.timeLastChanged = Time.get_ticks_usec()
		

class ChunkSet:
	var chunkSize: Vector2i
	var chunks: Array
	var chunk_count: int
	var generator: ChunkGenerator
	var chunk_references: Array
	func _init( rd: RenderingDevice, chunk_size: Vector2i, _chunk_count: int, _generator: ChunkGenerator):
		self.chunkSize = chunk_size
		self.chunks = []
		self.chunk_references=[]
		self.generator= _generator
		self.chunk_count = _chunk_count
		var chunk_count_x = int(sqrt(_chunk_count))
		var chunk_count_y = int(ceil(float(_chunk_count) / chunk_count_x))
		for y in range(-chunk_count_y/2, chunk_count_y/2):
			for x in range(-chunk_count_x/2, chunk_count_x/2):
				self.chunks.append(Chunk.new(chunk_size, Vector2i(x*chunk_size.x, y*chunk_size.y), generator._seed))
				self.chunks[-1]._map(rd,Vector2i(x*chunk_size.x, y*chunk_size.y), chunk_size, generator)
				self.chunks[-1].timeLastAccessed = Time.get_ticks_usec()
				self.chunks[-1].changedOnCpu = true
				self.chunks[-1].maybeChangedOnScreen = false
				self.chunks[-1].maybeChangedOnGpu = false
	func _get_chunk(xy: Vector2i, rd: RenderingDevice = null) -> Chunk:
		for chunk in self.chunks:
			if xy.x< chunk.xy.x or xy.x >= chunk.xy.x + chunk.size.x or \
				xy.y < chunk.xy.y or xy.y >= chunk.xy.y + chunk.size.y:
				continue
			return chunk
		return null
		
	func _get_region(rd: RenderingDevice, xy: Vector2i, size: Vector2i) -> Array:
		var region_chunks = []
		for xi in range(xy.x, xy.x + size.x, self.chunkSize.x):
			for yi in range(xy.y, xy.y + size.y,self.chunkSize.y):
				var chunk = self._get_chunk(Vector2i(xi, yi), rd)
				if chunk:
					chunk.timeLastAccessed = Time.get_ticks_usec()
					region_chunks.append(chunk)
				else:
					self._swap_load_chunk(rd, Vector2i(xi, yi),  self.generator)
					print_debug("reloaded chunk from file with x=%d,y=%d"%[xi,yi])
					region_chunks.append(self._get_chunk(Vector2i(xi, yi)))


		return region_chunks
	func _swap_load_chunk(rd: RenderingDevice, xy: Vector2i, _generator: ChunkGenerator)-> Chunk:
		var chunk = self._get_chunk(xy)
		if chunk:
			#chunk._map(rd,xy_rounded, self.chunk_size, self.generator)
			chunk.timeLastAccessed = Time.get_ticks_usec()
			chunk.changedOnCpu = true
			chunk.maybeChangedOnScreen = false
			chunk.maybeChangedOnGpu = false
			return chunk
		else:
			print_debug("Chunk not found at position: ", xy)
			var xy_rounded=Vector2i(floor(xy.x/float(chunkSize.x))*chunkSize.x,floor(xy.x/float(chunkSize.x))*chunkSize.x)
			var oldest_chunk_index=_find_oldest_chunk_index()
			if oldest_chunk_index != -1:
				var oldest_chunk = self.chunks[oldest_chunk_index]
				oldest_chunk._unmap(rd)
				oldest_chunk._map(rd,xy_rounded, self.chunkSize, generator)
				oldest_chunk.timeLastAccessed = Time.get_ticks_usec()
				oldest_chunk.changedOnCpu = true
				return oldest_chunk
			else:
				print_debug("No chunks available to swap out.")
				return null
	func _update_chunklist(rd: RenderingDevice)->ChunkSet:
		for ref in self.chunk_references:
			var xy = ref[0]
			var chunk = self._get_chunk(xy)
			if(!chunk):
				chunk=self._swap_load_chunk(rd, xy, self.generator)
			else:
				chunk.timeLastAccessed = Time.get_ticks_usec()
				chunk.changedOnCpu = true
		self.chunk_references=[]
		return self
	func _find_oldest_chunk_index() -> int:
		var oldest_time = Time.get_ticks_usec()
		var oldest_index = -1
		for i in range(self.chunks.size()):
			if self.chunks[i].timeLastAccessed < oldest_time:
				oldest_time = self.chunks[i].timeLastAccessed
				oldest_index = i
		return oldest_index
	func _unmap_all_chunks(rd: RenderingDevice):
		for chunk in self.chunks:
			chunk._unmap(rd)
			chunk.timeLastAccessed = Time.get_ticks_usec()
			chunk.changedOnCpu = false
			chunk.maybeChangedOnGpu = false
	func _save_all_chunks(rd: RenderingDevice):
		for chunk in self.chunks:
			chunk._unmap(rd)
	func maxVector2i(x:Vector2i, y:Vector2i) -> Vector2i:
		var z: Vector2i=Vector2i(0,0);
		z.x=max(x.x,y.x)
		z.y=max(x.y,y.y)
		return z
	func minVector2i(x:Vector2i, y:Vector2i) -> Vector2i:
		var z: Vector2i=Vector2i(0,0);
		z.x=min(x.x,y.x)
		z.y=min(x.y,y.y)
		return z
	func _copy_region_to_screen(rd: RenderingDevice, region: Array, textures: Array, origin: Vector2i, screen_size: Vector2i) -> ChunkSet:
		for chunk in region:
			if chunk.maybeChangedOnScreen:
				continue
			var chunk_screen_start = chunk.xy - origin;
			var chunk_screen_end = chunk_screen_start + chunk.size;
			chunk_screen_end=maxVector2i(minVector2i(chunk_screen_end, screen_size), Vector2i(0, 0));
			chunk_screen_start=maxVector2i(minVector2i(chunk_screen_start, screen_size), Vector2i(0,0));
			var chunk_world_start = chunk_screen_start + origin-chunk.xy;
			if(chunk_screen_start.x >= chunk_screen_end.x or
				chunk_screen_start.y >= chunk_screen_end.y):
				continue # Cull chunks
			for index_of_texture in range	(len(textures)):
				if index_of_texture >= len(chunk.textures):
					print_debug("chunk is missing GPU data and may not be compatible with the compute shader.")
				else:
					var texture = chunk.textures[index_of_texture] # Skip empty texture
					var err=rd.texture_copy(
						texture,
						textures[index_of_texture],
						Vector3(chunk_world_start.x,chunk_world_start.y,0),
						Vector3(chunk_screen_start.x, chunk_screen_start.y,0),
						Vector3(
							chunk_screen_end.x - chunk_screen_start.x,
							chunk_screen_end.y - chunk_screen_start.y,
							0),
						0,0,0,0)
					if err!=0:
						print_debug(err)
			print_debug("copying chunk to screen with x0=%d,y0=%d"%[chunk.xy.x,chunk.xy.y])
			chunk.maybeChangedOnScreen=true
			chunk.maybeChangedOnGpu=false
		return self
	func _copy_screen_to_region(rd: RenderingDevice, textures: Array, origin: Vector2i, screen_size: Vector2i) -> ChunkSet:
		for i in range(len(textures)):
			var texture = textures[i]
			for chunk: Chunk in self._get_region(rd, origin, screen_size):
				if chunk==null:
					continue
				if not chunk.maybeChangedOnScreen:
					continue
				var chunk_screen_start=chunk.xy-origin;
				var chunk_screen_end=chunk_screen_start+self.chunkSize;
				chunk_screen_end=maxVector2i(minVector2i(chunk_screen_end, screen_size), Vector2i(0, 0));
				chunk_screen_start=minVector2i(maxVector2i(chunk_screen_start, Vector2i(0, 0)), Vector2i(screen_size.x, screen_size.y));
				var chunk_world_start = chunk_screen_start+ origin-chunk.xy;
				if(chunk_screen_start.x >= chunk_screen_end.x or
				chunk_screen_start.y >= chunk_screen_end.y):
					continue # Cull chunks
				if chunk.textures.size()==0:
					continue
				var err=rd.texture_copy(
					texture,
					chunk.textures[i],
					Vector3(chunk_screen_start.x, chunk_screen_start.y,0),
					Vector3(chunk_world_start.x,chunk_world_start.y,0),
					Vector3(
						chunk_screen_end.x - chunk_screen_start.x,
						chunk_screen_end.y - chunk_screen_start.y,
						0),
					0,0,0,0)
				print_debug("copying screen back to chunk with x0=%d,y0=%d"%[chunk.xy.x,chunk.xy.y])
				if err!=0:
					print_debug(err)
				chunk.maybeChangedOnGpu = true
				chunk.maybeChangedOnScreen = false
				chunk.timeLastAccessed = Time.get_ticks_usec()
				chunk.timeLastChanged = Time.get_ticks_usec()
				#chunk._read_from_gpu(rd)	
		return self
	func _prepare_compute_shader_stage(rd: RenderingDevice, textures_in: Array, _textures_out: Array,  push: PushConstantStruct, origin: Vector2i, screen_size: Vector2i) -> ChunkSet:
		var region_size := push.chunkSize
		var region: Array = self._get_region(rd, origin, region_size)
		if region.size() == 0:
			print_debug("No chunks visible in region at origin: ", origin)
		self._copy_region_to_screen(rd, region, textures_in, origin,screen_size)
			# Bind the textures to the compute shader stage
		return self
	func _after_compute_shader_stages(rd: RenderingDevice, textures: Array, origin: Vector2i, screen_size: Vector2i) -> ChunkSet:
		# Copy the screen data back to the chunks
		self._copy_screen_to_region(rd, textures, origin, screen_size)
		return self
class TestGenerator extends ChunkGenerator:
	var mats: Dictionary={}
	var _seed: int
	func _init(_seed: int, _mats: Dictionary):
		self._seed = _seed
		self.mats = _mats
	func _generate_chunk_data(size: Vector2i, xy: Vector2i, data: PackedByteArray, _seed: int):
		var rng = RandomNumberGenerator.new()
		rng.randomize()
		rng.seed = _seed + xy.x * 1000 + xy.y * 1000
		for y in range(size.y):
			for x in range(size.x):
				var X=x+xy.x
				var Y=y+xy.y
				if Y<20:
					self.mats["stone"]._pack(data,size,x,y)
				elif(Y>=20.0+40.0*sin(X*0.25)):
					self.mats["air"]._pack(data,size,x,y)
				else:
					self.mats["water"]._pack(data,size, x,y)
		return data
	func _populate_chunk_entities(_size: Vector2i, _xy: Vector2i, _data: PackedByteArray, _seed: int)->Array:
		return []
		
var chunk_set:ChunkSet = null
var ComputeShaderStages: Array = []
const chunk_size = Vector2i(256*2,256*2) # Size of each chunk in pixels
var screen_size : Vector2i # Size of the screen in pixels
var compute_lists: Array = []
var border = 8# Border size around the screen
var output_texture: RID = RID()
var push: PushConstantStruct
var frame_counter: int = 0
var tprev: float = 0.0
func _ready():
	# Create a rendering device and a compute shader stage
	if rd==null:
		rd = RenderingServer.create_local_rendering_device()
	SetupMaterials()
	screen=$Camera2D
	var screenRes=screen.get_viewport_rect().size
	var aspect=screenRes.x/float(screenRes.y)
	screen_size=Vector2i(aspect*256+border*2,256+border*2)
	var generator = TestGenerator.new(12345,{air=AIR,water=WATER, stone=STONE}) # Seed for random generation
	
	var chunk_count = 16 # Number of chunks to generate
	chunk_set = ChunkSet.new(rd, chunk_size, chunk_count, generator)
	_compute_ready(chunk_set)
func _compute_ready(chunk_set: ChunkSet):
	# create 7 storage textures for the screen
	chunk_set._update_chunklist(rd)
	const formats:=[
		RenderingDevice.DATA_FORMAT_R32G32B32A32_SINT,
		RenderingDevice.DATA_FORMAT_R32G32B32A32_SINT,
		RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT,
		RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT,
		RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT,
		RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT,
		RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT]
	var bytes: Array=[4,4,2,4,2,2,4]
	for i in range(7):
		var screenData=PackedByteArray()
		screenData.resize(screen_size.x*screen_size.y*bytes[i]*4)
		screenData.fill(0)
		var texture: RID = Chunk.createTextureForCompute(rd, screen_size.x, screen_size.y, formats[i], screenData, 2)
		screen_textures_in.append(texture)
	var output_data=PackedByteArray()
	output_data.resize(16*screen_size.x*screen_size.y)
	output_data.fill(0)
	output_texture = Chunk.createTextureForCompute(rd, screen_size.x, screen_size.y, RenderingDevice.DATA_FORMAT_R32G32B32A32_SFLOAT, output_data,0)
	out_textures=[]
	out_textures.append(output_texture)
	#group size for the compute shader	
	push = PushConstantStruct.new(pixels_per_meter, screen_size, Vector2i(border, border))
	push.gravity = Vector2(0.0, -1000.0)
	# Load and bind compute shader stages
	ComputeShaderStages.append(ComputeShaderStage.new()._load_from_file(rd,"res://compute/pass_sand.glsl")._bind_textures(rd, screen_textures_in, out_textures))
	ComputeShaderStages.append(ComputeShaderStage.new()._load_from_file(rd,"res://compute/advect.glsl")._bind_textures(rd, screen_textures_in, out_textures))
	ComputeShaderStages.append(ComputeShaderStage.new()._load_from_file(rd,"res://compute/diffuse_vel.glsl")._bind_textures(rd, screen_textures_in, out_textures))
	ComputeShaderStages.append(ComputeShaderStage.new()._load_from_file(rd,"res://compute/diffuse_pressure.glsl")._bind_textures(rd,screen_textures_in, out_textures))
	ComputeShaderStages.append(ComputeShaderStage.new()._load_from_file(rd,"res://compute/project_vel.glsl")._bind_textures(rd,screen_textures_in, out_textures))
	#ComputeShaderStages.append(ComputeShaderStage.new()._load_from_file(rd,"res://compute/pass_final.glsl")._bind_textures(rd, screen_textures_in, out_textures))
	for i in range(len(ComputeShaderStages)):
		pipelines.append(rd.compute_pipeline_create(ComputeShaderStages[i].shader))
	frame_counter=0;
	global_pass_index=0
	
var view_origin:=Vector2i(0,0)
func _compute_process(delta: float):
	if chunk_set == null:
		return
	#chunk_set._update_chunklist(rd)
	# Run the compute shader stage
	
	var numIters=[ 4,1,30,30,1,1 ] # Number of iterations for each compute shader stage
	var randomIterationIndex=[false,false,false,false,false,false]
	chunk_set._prepare_compute_shader_stage(rd, screen_textures_in, screen_textures_in, push, view_origin, screen_size)
	#rd.barrier(RenderingDevice.BARRIER_MASK_COMPUTE|RenderingDevice.BARRIER_MASK_TRANSFER)
	compute_lists=[]
	for i in range(len(ComputeShaderStages)):
		
		var stage : ComputeShaderStage = ComputeShaderStages[i]
		compute_lists.append(rd.compute_list_begin())
		rd.compute_list_bind_compute_pipeline(compute_lists[i], pipelines[i])
		global_pass_index+=stage._run_compute_shader_stage(rd, compute_lists[i], work_group_size, push, global_pass_index, t, numIters[i], true, false, randomIterationIndex[i])
		assert(rd.compute_pipeline_is_valid(pipelines[i]))
		push.iterationIndex=0
		push.num_iters=1
	rd.submit()
	rd.sync()
		#rd.barrier(RenderingDevice.BARRIER_MASK_COMPUTE|RenderingDevice.BARRIER_MASK_TRANSFER)
	
	chunk_set._after_compute_shader_stages(rd, screen_textures_in, view_origin, screen_size)
	#Clear the frame texture	
#	RenderingServer.call_on_render_thread(copy_frame.bind(output_texture,screen,screen_src_tex))
	# Update the push constant with the current time
	push._frame(delta)
	push._iter(0,1)
	t+=delta
	num_frames+=1
	colors = rd.texture_get_data(output_texture, 0)
	var screen_image =Image.create_from_data(screen_size.x, screen_size.y, false, Image.FORMAT_RGBAF, colors)
	if t-delta<0:
		screen_tex.create_from_image(screen_image)
	else:
		screen_tex.set_image(screen_image)
	screen_tex.draw(screen.get_canvas_item(),Vector2i.ZERO)
	screen_image.save_png("res://compute/frames/%d.png"%(frame_counter))
func _process(delta):
	_compute_process(delta)
	if t-tprev >= 3.0:
		print_debug("Current time: ", t)
		print_debug("ms per frame: ", delta * 1000.0)
		print_debug("average_ms_per_frame: ", (t-tprev)/num_frames*1000.0)
		print_debug("Chunks loaded: ", chunk_set.chunks.size())
		tprev = t
		frame_counter += 1
		num_frames=0
	
